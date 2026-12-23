import AppKit
import Testing
import Foundation
import CoreGraphics
@testable import DebutCore

private final class DelayedCaptureWindowService: WindowService, @unchecked Sendable {
    let captureDelay: TimeInterval
    let capturedImage: CGImage?
    let perWindowDelay: [CGWindowID: TimeInterval]

    init(
        captureDelay: TimeInterval,
        capturedImage: CGImage? = nil,
        perWindowDelay: [CGWindowID: TimeInterval] = [:]
    ) {
        self.captureDelay = captureDelay
        self.capturedImage = capturedImage
        self.perWindowDelay = perWindowDelay
    }

    func listRunningApps() -> [AppInfo] { [] }
    func listWindows() -> [WindowInfo] { [] }
    func listAllWindowIDs() -> Set<CGWindowID>? { nil }

    func captureWindowImages(
        windowIDs: [CGWindowID],
        budget: PreviewCaptureBudget,
        onEnumerated: @escaping @Sendable ([CGWindowID]) -> Void,
        onCapture: @escaping @Sendable (WindowImageCapture) -> Void
    ) async {
        onEnumerated(capturedImage == nil ? [] : windowIDs)
        await withTaskGroup(of: WindowImageCapture?.self) { group in
            for windowID in windowIDs {
                group.addTask { [captureDelay, capturedImage, perWindowDelay] in
                    let delay = perWindowDelay[windowID] ?? captureDelay
                    try? await Task.sleep(for: .seconds(delay))
                    return capturedImage.map {
                        WindowImageCapture(windowID: windowID, image: $0)
                    }
                }
            }
            for await capture in group {
                if let capture { onCapture(capture) }
            }
        }
    }

    func raiseWindow(windowID: CGWindowID) -> Bool { true }
    func frontWindow(windowID: CGWindowID, ownerPID: pid_t) -> Bool { true }
    func activateApp(pid: pid_t) -> Bool { true }
    func activateApp(bundleID: String) -> Bool { true }
    func terminateApp(pid: pid_t) -> Bool { true }
    func isAccessibilityEnabled() -> Bool { true }
}

private final class PreviewRefreshDelegate: SpaceControllerDelegate, @unchecked Sendable {
    let overlayOpened = DispatchSemaphore(value: 0)
    let overlayClosed = DispatchSemaphore(value: 0)
    let overlayUpdated = DispatchSemaphore(value: 0)
    var onOverlayOpened: (@Sendable () -> Void)?
    private let lock = NSLock()
    private var storedPreviewSets: [Set<CGWindowID>] = []
    private var storedOverlayWindowIDSets: [Set<CGWindowID>] = []
    private var storedPresentationContexts: [OverlayPresentationContext] = []

    var previewSets: [Set<CGWindowID>] {
        lock.withLock { storedPreviewSets }
    }

    var presentationContexts: [OverlayPresentationContext] {
        lock.withLock { storedPresentationContexts }
    }

    var overlayWindowIDSets: [Set<CGWindowID>] {
        lock.withLock { storedOverlayWindowIDSets }
    }

    func spaceControllerDidOpenOverlay(_ controller: SpaceController) {
        onOverlayOpened?()
        overlayOpened.signal()
    }

    func spaceControllerDidOpenOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?
    ) {
        if let overlayPresentation {
            lock.withLock { storedPresentationContexts.append(overlayPresentation) }
        }
        onOverlayOpened?()
        overlayOpened.signal()
    }

    func spaceControllerDidCloseOverlay(_ controller: SpaceController) {
        overlayClosed.signal()
    }

    private var storedCloseFades: [Bool] = []
    var closeFades: [Bool] { lock.withLock { storedCloseFades } }

    func spaceControllerDidCloseOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?,
        fades: Bool
    ) {
        lock.withLock { storedCloseFades.append(fades) }
        overlayClosed.signal()
    }

    func spaceControllerDidUpdateSelection(_ controller: SpaceController) {
        lock.withLock {
            storedPreviewSets.append(Set(controller.windowPreviews.keys))
            storedOverlayWindowIDSets.append(Set(
                controller.overlaySpaceManager.allSpaces.flatMap { $0.windows.map(\.windowID) }
            ))
        }
        overlayUpdated.signal()
    }

    func spaceControllerDidSwitchSpace(_ controller: SpaceController) {}
    func spaceControllerDidMutateState(_ controller: SpaceController) {}
}

// Parallel suites can starve the main queue for seconds, so waits that only
// assert a callback eventually arrives use a generous ceiling. Waits that
// assert timing keep an explicit lower bound instead of a tight ceiling.
private let livenessTimeout: TimeInterval = 10

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value = Date(timeIntervalSinceReferenceDate: 0)

    var now: Date { lock.withLock { value } }

    func advance(by interval: TimeInterval) {
        lock.withLock { value += interval }
    }
}

/// Polls instead of sleeping a fixed span, so a loaded machine slows the test down
/// rather than failing it.
@MainActor
private func waitUntil(
    timeout: TimeInterval = livenessTimeout,
    _ condition: () -> Bool
) async -> Bool {
    let deadline = Date() + timeout
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return condition()
}

extension DispatchSemaphore {
    /// Suspends rather than blocks, so the main queue keeps delivering the controller's work.
    @MainActor
    func signalled(by deadline: DispatchTime) async -> DispatchTimeoutResult {
        while !isSignalled() {
            guard DispatchTime.now() < deadline else { return .timedOut }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return .success
    }

    private func isSignalled() -> Bool { wait(timeout: .now()) == .success }
}

/// Every window asked for by capture calls made after the first `since` calls. An overlay open
/// can make two: the front window at the press, the rest after the reveal (KHA-1086).
private func requestedIDs(_ service: MockWindowService, since mark: Int) -> Set<CGWindowID> {
    Set(service.captureRequests.dropFirst(mark).flatMap { $0 })
}

// The controller hands work to the main queue. Driven from another thread, that work ran in the
// middle of a test's own calls and crashed the suite under load; on the main actor it runs only
// while a test awaits.
@Suite("SpaceController", .serialized)
@MainActor
struct SpaceControllerTests {

    @Test("Quick release finalizes its correlated presentation as cancelled")
    @MainActor
    func quickReleaseFinalizesPresentationTrace() throws {
        let performance = PerformanceRecorder(resourceReader: UnavailableProcessResourceReader())
        let overlay = OverlayPresentationRecorder(performanceRecorder: performance)
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            overlayPresentationDelay: 1,
            focusedWindowSnapshotProvider: { .unfocused },
            overlayPresentationRecorder: overlay
        )
        let context = overlay.begin(configuredDelayMilliseconds: 1_000)

        controller.handleKeyEvent(.cmdTabHold, overlayPresentation: context)
        controller.handleKeyEvent(.cmdRelease)

        let trace = try #require(overlay.snapshot().completed.last)
        #expect(trace.traceID == context.traceID)
        #expect(trace.outcome == .releasedBeforePresentation)
        #expect(trace.phases.contains { $0.phase == .focusProbeCompleted })
        #expect(trace.phases.contains { $0.phase == .presentationScheduled })
        #expect(performance.snapshot().recent.allSatisfy {
            $0.operation != .overlayEndToEndVisible
        })
    }

    /// E2E observes a running session only through the snapshot's state block, and a held-Tab
    /// sequence reports nothing else. Filing that block with the `key_event` that precedes the
    /// handler leaves every reading one keystroke behind, which reads as a selection that never
    /// moved — and then as one that moves the wrong way when the next keystroke publishes it.
    @Test("The state block reflects the selection the key event just produced")
    @MainActor
    func keyEventPublishesTheSelectionItProduced() throws {
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let spaceID = controller.spaceManager.spaces[0].id
        for id in 1...3 {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: CGWindowID(id),
                    ownerBundleID: "com.test.\(id)",
                    ownerName: "App \(id)",
                    windowTitle: "W\(id)"
                ),
                toSpaceID: spaceID
            )
        }

        controller.handleKeyEvent(.cmdTabHold)
        controller.handleKeyEvent(.cmdTabHold)
        DiagnosticReporter.shared.flush()

        #expect(controller.selectedWindowIndex == 2)
        #expect(publishedState()["selectedWindowIndex"] == "2")
    }

    private func publishedState() -> [String: String] {
        guard let data = try? Data(contentsOf: DiagnosticReporter.diagnosticFile),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let state = object["state"] as? [String: String]
        else { return [:] }
        return state
    }

    @Test("A fullscreen frontmost app still gets the overlay")
    func fullscreenAppStillPresentsOverlay() throws {
        let performance = PerformanceRecorder(resourceReader: UnavailableProcessResourceReader())
        let overlay = OverlayPresentationRecorder(performanceRecorder: performance)
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            focusedWindowSnapshotProvider: {
                FocusedWindowSnapshot(
                    frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                    isFullscreen: true
                )
            },
            overlayPresentationRecorder: overlay
        )
        let context = overlay.begin(configuredDelayMilliseconds: 80)

        controller.handleKeyEvent(.cmdTabHold, overlayPresentation: context)

        #expect(controller.isSpaceManagerVisible)
        #expect(overlay.snapshot().completed.isEmpty)
        let trace = try #require(overlay.snapshot().active.first)
        #expect(trace.phases.contains { $0.phase == .controllerAccepted })
    }

    @Test("The overlay records that its window was fullscreen")
    @MainActor
    func fullscreenStateIsObservable() {
        // E2E can only tell a fullscreen presentation from an ordinary one through the
        // diagnostic state block, so the probe's answer has to outlive the probe.
        var snapshot = FocusedWindowSnapshot(frame: nil, isFullscreen: true)
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            overlayPresentationDelay: 0,
            focusedWindowSnapshotProvider: { snapshot }
        )

        controller.handleKeyEvent(.cmdTabHold)
        #expect(controller.focusedWindowIsFullscreen)

        controller.handleKeyEvent(.cmdRelease)
        snapshot = .unfocused
        controller.handleKeyEvent(.cmdTabHold)
        #expect(!controller.focusedWindowIsFullscreen)
    }

    @Test("Opening the overlay publishes the focused window's frame for display targeting")
    @MainActor
    func overlayPublishesFocusedWindowFrame() {
        let frame = CGRect(x: 1920, y: 200, width: 900, height: 700)
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            overlayPresentationDelay: 0,
            focusedWindowSnapshotProvider: {
                FocusedWindowSnapshot(frame: frame, isFullscreen: false)
            }
        )

        controller.handleKeyEvent(.cmdTabHold)

        #expect(controller.focusedWindowFrame == frame)
    }

    @Test("Production overlay opening uses cached focus geometry")
    @MainActor
    func overlayUsesCachedFocusGeometry() {
        let frame = CGRect(x: 1920, y: 200, width: 900, height: 700)
        var manager = SpaceManager()
        manager.addWindow(
            SpaceWindow(
                windowID: 42,
                ownerBundleID: "com.example.cached",
                ownerName: "Cached",
                windowTitle: "Window",
                ownerPID: 4242
            ),
            toSpaceID: manager.activeSpaceID
        )
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            spaceManager: manager,
            overlayPresentationDelay: 0
        )
        controller.recordWindowSizes([
            WindowInfo(
                windowID: 42,
                ownerBundleID: "com.example.cached",
                ownerName: "Cached",
                ownerPID: 4242,
                title: "Window",
                bounds: frame,
                isOnScreen: true
            ),
        ])
        controller.recordWindowActivation(windowID: 42)

        controller.handleKeyEvent(.cmdTabHold)

        #expect(controller.focusedWindowID == 42)
        #expect(controller.focusedWindowFrame == frame)
    }

    @Test("A focused window resize refreshes cached fullscreen geometry")
    @MainActor
    func focusedResizeRefreshesCachedFullscreenGeometry() throws {
        let screen = try #require(NSScreen.main)
        let initialFrame = CGRect(
            origin: screen.frame.origin,
            size: CGSize(width: screen.frame.width / 2, height: screen.frame.height / 2)
        )
        var manager = SpaceManager()
        manager.addWindow(
            SpaceWindow(
                windowID: 42,
                ownerBundleID: "com.example.cached",
                ownerName: "Cached",
                windowTitle: "Window",
                ownerPID: 4242
            ),
            toSpaceID: manager.activeSpaceID
        )
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            spaceManager: manager,
            overlayPresentationDelay: 0
        )
        controller.recordWindowSizes([
            WindowInfo(
                windowID: 42,
                ownerBundleID: "com.example.cached",
                ownerName: "Cached",
                ownerPID: 4242,
                title: "Window",
                bounds: initialFrame,
                isOnScreen: true
            ),
        ])
        controller.recordWindowActivation(windowID: 42)
        controller.recordWindowSize(windowID: 42, size: screen.frame.size)

        controller.handleKeyEvent(.cmdTabHold)

        #expect(controller.focusedWindowFrame?.size == screen.frame.size)
        #expect(controller.focusedWindowIsFullscreen)
    }

    @Test("A rejected overlay leaves no stale focused frame behind")
    @MainActor
    func rejectedOverlayClearsFocusedWindowFrame() {
        // The frame decides which display the overlay opens on, so a frame kept from an
        // earlier open would aim the next presentation at the wrong screen.
        var snapshot = FocusedWindowSnapshot(
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            isFullscreen: false
        )
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            overlayPresentationDelay: 0,
            focusedWindowSnapshotProvider: { snapshot }
        )
        controller.handleKeyEvent(.cmdTabHold)
        controller.handleKeyEvent(.cmdRelease)

        snapshot = FocusedWindowSnapshot(frame: nil, isFullscreen: true)
        controller.handleKeyEvent(.cmdTabHold)

        #expect(controller.focusedWindowFrame == nil)
    }

    @Test("Presentation deadline preserves the originating trace")
    func presentationDeadlinePreservesTrace() async throws {
        let performance = PerformanceRecorder(resourceReader: UnavailableProcessResourceReader())
        let overlay = OverlayPresentationRecorder(performanceRecorder: performance)
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            overlayPresentationDelay: 0,
            focusedWindowSnapshotProvider: { .unfocused },
            overlayPresentationRecorder: overlay
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let context = overlay.begin(configuredDelayMilliseconds: 0)

        controller.handleKeyEvent(.cmdTabHold, overlayPresentation: context)

        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(delegate.presentationContexts == [context])
        let phases = try #require(overlay.snapshot().active.first).phases.map(\.phase)
        #expect(phases.contains(.presentationDeadlineFired))
    }

    private func makeTestImage() -> CGImage {
        let data: UnsafeMutableRawPointer? = nil
        let ctx = CGContext(
            data: data, width: 2, height: 1, bitsPerComponent: 8, bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(CGColor(gray: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.setFillColor(CGColor(gray: 1, alpha: 1))
        ctx.fill(CGRect(x: 1, y: 0, width: 1, height: 1))
        return ctx.makeImage()!
    }

    /// A blank capture shaped like one ScreenCaptureKit actually returns: window-sized, and
    /// rounded, so its corners are transparent. An opaque 2x1 swatch stood in for this before and
    /// let the real case through — corners give a bare `max > min` a second luminance, so a blank
    /// Electron window read as content and overwrote the good preview.
    private func makeBlankWindowCaptureImage() -> CGImage {
        let width = 356
        let height = 640
        let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.addPath(CGPath(
            roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
            cornerWidth: 12, cornerHeight: 12, transform: nil
        ))
        ctx.clip()
        ctx.setFillColor(CGColor(gray: 0.5, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func makeController() -> (SpaceController, MockWindowService, MockKeyboardService) {
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        return (controller, windowService, keyboardService)
    }

    // Raising every window was the desktop-surface architecture lifting them above the
    // wallpaper overlay one at a time. Spaces are real desktops now, so macOS reveals the
    // whole space in one transition and only the requested window is touched.
    @Test("Cross-space switch raises the requested window")
    func switchSpace() {
        let (controller, windowSvc, _) = makeController()
        let spaceAID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let spaceBID = controller.spaceManager.spaces[1].id

        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceAID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceBID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceBID)
        controller.spaceManager.activateSpace(id: spaceAID)

        controller.switchToSpace(id: spaceBID, raiseWindowID: 202)

        #expect(windowSvc.raisedWindowIDs.contains(202))
        #expect(!windowSvc.raisedWindowIDs.contains(303))
    }

    @Test("Window switch raises selected window")
    func windowSwitch() {
        let (controller, windowSvc, _) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)

        controller.switchToSpace(id: spaceID, raiseWindowID: 202)

        #expect(windowSvc.raisedWindowID == 202)
    }

    @Test("A hosted window activates its owning process instead of its host bundle")
    func hostedWindowActivatesOwnerProcess() {
        let (controller, windowService, _) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 31117,
                ownerBundleID: "com.codeweavers.CrossOver",
                ownerName: "王様恋愛【体験版】.exe",
                windowTitle: "王様恋愛 Ver1.00",
                ownerPID: 79240
            ),
            toSpaceID: spaceID
        )

        controller.switchToSpace(id: spaceID, raiseWindowID: 31117)

        #expect(windowService.raisedWindowID == 31117)
        #expect(windowService.frontedWindows
            == [FrontWindowRequest(windowID: 31117, ownerPID: 79240)])
        #expect(windowService.activatedBundleID == nil)
    }

    @Test("Focusing a window fronts it through the window server")
    func focusFrontsWindowThroughWindowServer() {
        let (controller, windowService, _) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: spaceID
        )

        controller.switchToSpace(id: spaceID, raiseWindowID: 202)

        #expect(windowService.frontedWindows
            == [FrontWindowRequest(windowID: 202, ownerPID: 4242)])
        // AppKit's request is advisory and macOS declines it for a background regular app, so a
        // successful fronting must not be followed by one that can silently do nothing.
        #expect(windowService.activatedPID == nil)
        #expect(windowService.activatedBundleID == nil)
    }

    @Test("A refused fronting falls back to the AppKit activation request")
    func refusedFrontingFallsBackToActivation() {
        let (controller, windowService, _) = makeController()
        windowService.frontWindowResult = false
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: spaceID
        )

        controller.switchToSpace(id: spaceID, raiseWindowID: 202)

        #expect(windowService.frontedWindows
            == [FrontWindowRequest(windowID: 202, ownerPID: 4242)])
        #expect(windowService.activatedPID == 4242)
    }

    /// A pid that has gone stale answers no running application, and a fronting request for a
    /// window the server has forgotten is declined. Neither is a reason to leave the app behind.
    @Test("A refused process activation falls back to the owning bundle")
    func refusedProcessActivationFallsBackToBundle() {
        let (controller, windowService, _) = makeController()
        windowService.frontWindowResult = false
        windowService.activateAppResult = false
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: spaceID
        )

        controller.switchToSpace(id: spaceID, raiseWindowID: 202)

        #expect(windowService.activatedPID == 4242)
        #expect(windowService.activatedBundleID == "com.b")
    }

    @Test("A refused fronting never activates an app that has a window on another desktop")
    func refusedFrontingWithholdsActivationOfAppSpanningDesktops() {
        let (controller, windowService, _) = makeController()
        windowService.frontWindowResult = false
        let originID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let destinationID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T1", ownerPID: 4242),
            toSpaceID: originID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: destinationID
        )
        controller.spaceManager.activateSpace(id: originID)

        controller.switchToSpace(id: destinationID, raiseWindowID: 202)

        #expect(windowService.activatedPID == nil)
        #expect(windowService.activatedBundleID == nil)
    }

    @Test("A withheld fronting is retried through the window server")
    func withheldFrontingIsRetriedThroughWindowServer() {
        let (controller, windowService, _) = makeController()
        windowService.frontWindowResult = false
        let originID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let destinationID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T1", ownerPID: 4242),
            toSpaceID: originID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: destinationID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C",
                        windowTitle: "T3", ownerPID: 5353),
            toSpaceID: destinationID
        )
        controller.spaceManager.activateSpace(id: originID)
        controller.switchToSpace(id: destinationID, raiseWindowID: 202)
        windowService.frontWindowResult = true

        #expect(controller.retryWithheldFront() == true)

        #expect(windowService.frontedWindows.suffix(1)
            == [FrontWindowRequest(windowID: 202, ownerPID: 4242)])
        #expect(windowService.activatedPID == nil)
        #expect(controller.spaceManager.spaces[1].windows.first?.windowID == 202)
    }

    @Test("A withheld fronting is dropped once another desktop is showing")
    func withheldFrontingIsDroppedAfterLeavingItsDesktop() {
        let (controller, windowService, _) = makeController()
        windowService.frontWindowResult = false
        let originID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let destinationID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T1", ownerPID: 4242),
            toSpaceID: originID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: destinationID
        )
        controller.spaceManager.activateSpace(id: originID)
        controller.switchToSpace(id: destinationID, raiseWindowID: 202)
        controller.spaceManager.activateSpace(id: originID)
        windowService.frontWindowResult = true
        let frontRequestsBeforeRetry = windowService.frontedWindows.count

        #expect(controller.retryWithheldFront() == false)

        #expect(windowService.frontedWindows.count == frontRequestsBeforeRetry)
    }

    @Test("A window with no owning process is activated by bundle")
    func windowWithoutOwnerProcessActivatesByBundle() {
        let (controller, windowService, _) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: spaceID
        )

        controller.switchToSpace(id: spaceID, raiseWindowID: 202)

        #expect(windowService.frontedWindows.isEmpty)
        #expect(windowService.activatedBundleID == "com.b")
    }

    @Test("Clicking a window immediately switches to its space and window")
    func mouseSelectionCommitsImmediately() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let firstSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let secondSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: firstSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: secondSpaceID
        )
        controller.spaceManager.activateSpace(id: firstSpaceID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        controller.commitOverlaySelection(spaceIndex: 1, windowIndex: 0)

        #expect(!controller.isSpaceManagerVisible)
        #expect(controller.spaceManager.activeSpaceID == secondSpaceID)
        #expect(windowSvc.raisedWindowID == 202)
        #expect(windowSvc.activatedBundleID == "com.b")
    }

    @Test("Command release activates the window last selected by pointer hover")
    func pointerHoverSelectionCommitsOnCommandRelease() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "Keyboard selection"
            ),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 202,
                ownerBundleID: "com.b",
                ownerName: "B",
                windowTitle: "Pointer selection"
            ),
            toSpaceID: spaceID
        )

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)

        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 0)
        #expect(controller.selectedWindowIndex == 1)
        keyboardSvc.simulateEvent(.cmdRelease)

        #expect(!controller.isSpaceManagerVisible)
        #expect(windowSvc.raisedWindowID == 101)
        #expect(windowSvc.activatedBundleID == "com.a")
    }

    @Test("Leaving a hovered preview restores the keyboard activation target")
    func pointerHoverSelectionClearsOnExit() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "First"),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Second"),
            toSpaceID: spaceID
        )

        keyboardSvc.simulateEvent(.cmdTabHold)
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 0)
        controller.updateOverlayPointerSelection(spaceIndex: nil, windowIndex: nil)
        keyboardSvc.simulateEvent(.cmdRelease)

        #expect(windowSvc.raisedWindowID == 202)
        #expect(windowSvc.activatedBundleID == "com.b")
    }

    @Test("Dropping a window first in the current space activates it on commit")
    func currentSpaceDropSelectionCommitsDroppedWindow() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: spaceID
        )

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.moveWindowByDrag(
            windowID: 202,
            fromSpaceIndex: 0,
            toSpaceIndex: 0,
            toWindowIndex: 0
        ))
        #expect(controller.keyboardWindowMoveAnimation == nil)
        keyboardSvc.simulateEvent(.cmdRelease)

        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [202, 101])
        #expect(windowSvc.raisedWindowID == 202)
        #expect(windowSvc.activatedBundleID == "com.b")
    }

    @Test("Cmd+Tab hold opens overlay")
    func cmdTabHold() {
        let (controller, _, keyboardSvc) = makeController()
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.isSpaceManagerVisible)
    }

    @Test("Command-Tab returns to the previous window before the launching app's window is discovered",
          arguments: [false, true])
    func cmdTabDuringLaunch(hold: Bool) {
        let (controller, windows, keyboard) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 97, ownerBundleID: "com.apple.mail", ownerName: "Mail", windowTitle: "Inbox"),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 4646, ownerBundleID: "company.thebrowser.dia", ownerName: "Dia", windowTitle: "New Tab"),
            toSpaceID: spaceID
        )
        controller.updateFrontmostApp(bundleID: "company.thebrowser.dia")
        controller.updateFrontmostApp(bundleID: "com.apple.Music")

        if hold {
            keyboard.simulateEvent(.cmdTabHold)
            #expect(controller.selectedWindowIndex == 0)
            keyboard.simulateEvent(.cmdRelease)
        } else {
            keyboard.simulateEvent(.cmdTabTap)
        }

        #expect(windows.raisedWindowID == 4646)
        #expect(windows.activatedBundleID == "company.thebrowser.dia")
    }

    @Test("Cmd+Tab from an excluded app starts on the space MRU window")
    func excludedAppCmdTabStartsAtMRU() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "MRU"),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Next"),
            toSpaceID: spaceID
        )
        controller.excludedBundleIDs = ["com.excluded"]
        controller.updateFrontmostApp(bundleID: "com.excluded")

        keyboardService.simulateEvent(.cmdTabHold)

        #expect(controller.selectedWindowIndex == 0)
    }

    @Test("Quick Cmd+Tab from an excluded app activates the space MRU app")
    func excludedAppQuickCmdTabActivatesMRU() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "MRU"),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Next"),
            toSpaceID: spaceID
        )
        controller.excludedBundleIDs = ["com.excluded"]
        controller.updateFrontmostApp(bundleID: "com.excluded")

        keyboardService.simulateEvent(.cmdTabTap)

        #expect(windowService.raisedWindowID == 101)
        #expect(windowService.activatedBundleID == "com.a")
    }

    @Test("Cmd+Tab handling returns before window preview capture finishes")
    func cmdTabReturnsBeforePreviewCaptureFinishes() async {
        let windowService = DelayedCaptureWindowService(captureDelay: 0.35)
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: controller.spaceManager.activeSpaceID
        )

        let start = ContinuousClock.now
        keyboardService.simulateEvent(.cmdTabHold)
        let handlingDuration = ContinuousClock.now - start

        #expect(handlingDuration < .milliseconds(50))
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
    }

    @Test("Quick Cmd+Tab release switches without presenting overlay UI")
    func quickCmdTabReleaseDoesNotPresentOverlay() async {
        let (controller, windowService, keyboardService) = makeController()
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.cmdRelease)

        #expect(await delegate.overlayOpened.signalled(by: .now() + 0.35) == .timedOut)
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .timedOut)
        #expect(windowService.raisedWindowID == 202)
        #expect(!controller.isSpaceManagerVisible)
    }

    @Test("A quick Command-Tab release verifies and retries the committed target")
    func quickCmdTabReleaseRetriesMissedDelivery() {
        let windowService = MockWindowService()
        windowService.frontmostPID = 11
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.source", ownerName: "Source",
                        windowTitle: "Source", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.target", ownerName: "Target",
                        windowTitle: "Target", ownerPID: 22),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.cmdRelease)
        #expect(controller.verifyPendingFocusDelivery())

        #expect(windowService.frontedWindows.map(\.windowID) == [202, 202])
    }

    /// The system switcher fades out only when a choice is committed — a released modifier or a
    /// clicked card — and vanishes when cancelled, by Escape or a click on the backdrop.
    @Test("Committing a selection closes the overlay with a fade, cancelling without one")
    func commitFadesAndCancelDoesNot() async {
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: keyboardService,
            overlayPresentationDelay: 0,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A",
                            windowTitle: "T\(windowID)"),
                toSpaceID: controller.spaceManager.activeSpaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        keyboardService.simulateEvent(.cmdRelease)
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .success)

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        keyboardService.simulateEvent(.escape)
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .success)
        keyboardService.simulateEvent(.cmdRelease)

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        controller.commitOverlaySelection(spaceIndex: 0, windowIndex: 1)
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .success)
        keyboardService.simulateEvent(.cmdRelease)

        keyboardService.simulateEvent(.altTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        controller.commitAltTabSelection(index: 1)
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .success)
        keyboardService.simulateEvent(.cmdRelease)

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        controller.dismissOverlayFromPointer()
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .success)
        keyboardService.simulateEvent(.cmdRelease)

        #expect(delegate.closeFades == [true, false, true, true, false])
    }

    @Test("Held Cmd+Tab presents overlay UI after a short delay")
    func heldCmdTabPresentsOverlayAfterDelay() async throws {
        let performance = PerformanceRecorder(resourceReader: UnavailableProcessResourceReader())
        let overlay = OverlayPresentationRecorder(performanceRecorder: performance)
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: keyboardService,
            overlayPresentationDelay: 0.2,
            focusedWindowSnapshotProvider: { .unfocused },
            overlayPresentationRecorder: overlay
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let context = overlay.begin(configuredDelayMilliseconds: 200)

        controller.handleKeyEvent(.cmdTabHold, overlayPresentation: context)

        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        let trace = try #require(overlay.snapshot().active.first { $0.traceID == context.traceID })
        let scheduled = try #require(trace.phases.first { $0.phase == .presentationScheduled })
        let deadline = try #require(trace.phases.first { $0.phase == .presentationDeadlineFired })
        #expect(deadline.elapsedMilliseconds - scheduled.elapsedMilliseconds >= 190)

        controller.handleKeyEvent(.escape, overlayPresentation: context)
        #expect(await delegate.overlayClosed.signalled(by: .now()) == .success)
    }

    @Test("Moving a window updates the visible overlay without reopening it")
    func movingWindowDoesNotReopenOverlay() async {
        let (controller, _, keyboardService) = makeController()
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        controller.overlayPresentationDelay = 0

        let sourceSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "T1"
            ),
            toSpaceID: sourceSpaceID
        )
        controller.spaceManager.activateSpace(id: sourceSpaceID)

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)

        keyboardService.simulateEvent(.moveWindowDown)

        #expect(await delegate.overlayUpdated.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await delegate.overlayOpened.signalled(by: .now() + 0.1) == .timedOut)
        #expect(controller.selectedSpaceIndex == 1)
        #expect(controller.spaceManager.spaces[1].windows.isEmpty)
        #expect(controller.overlaySpaceManager.spaces[1].windows.map(\.windowID) == [101])
        #expect(controller.keyboardWindowMoveAnimation == KeyboardWindowMoveAnimation(
            sequence: 1,
            windowID: 101,
            fromSpaceIndex: 0,
            fromWindowIndex: 0,
            toSpaceIndex: 1,
            toWindowIndex: 0
        ))
    }

    @Test("A release the tap saw before the hold delay ran keeps the overlay hidden")
    func releaseSeenBeforeStalledRevealKeepsOverlayHidden() async {
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: keyboardService,
            overlayPresentationDelay: 0.05,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateReleaseQueuedBehindStall()

        #expect(await delegate.overlayOpened.signalled(by: .now() + 0.3) == .timedOut)
        keyboardService.simulateEvent(.cmdRelease)
        #expect(!controller.isSpaceManagerVisible)
    }

    @Test("Configured overlay presentation delay controls the hold threshold")
    func configuredOverlayPresentationDelay() async {
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            overlayPresentationDelay: 0.5,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate

        keyboardService.simulateEvent(.cmdTabHold)

        // The injected delay must outlast the default threshold before opening.
        #expect(await delegate.overlayOpened.signalled(by: .now() + 0.25) == .timedOut)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
    }

    @Test("A capture landing behind the visible overlay updates its card without rebuilding the overlay")
    func visibleOverlayUpdatesCardInPlace() async {
        let windowService = DelayedCaptureWindowService(
            captureDelay: 0.35,
            capturedImage: makeTestImage()
        )
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: controller.spaceManager.activeSpaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)

        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        let rebuildsBeforeCapture = delegate.previewSets.count
        #expect(await waitUntil { controller.previewStore.slot(for: 101).image != nil })
        let preview = controller.windowPreviews[101]
        #expect(preview != nil)
        if let preview {
            #expect(WindowImageStatistics.holdsContent(preview))
        }
        #expect(delegate.previewSets.count == rebuildsBeforeCapture,
                "a preview landing must not rebuild the overlay")
    }

    @Test("Window previews reach their cards one at a time as concurrent captures finish")
    func previewsPublishIncrementally() async {
        let windowService = DelayedCaptureWindowService(
            captureDelay: 0,
            capturedImage: makeTestImage(),
            perWindowDelay: [101: 0.05, 202: 0.3]
        )
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            overlayPresentationDelay: 0,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T"),
                toSpaceID: controller.spaceManager.activeSpaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabHold)

        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil {
            controller.previewStore.slot(for: 101).image != nil
                && controller.previewStore.slot(for: 202).image != nil
        })
        #expect(delegate.previewSets.isEmpty, "no capture may rebuild the overlay")
    }

    // MARK: - Preview cache

    private func makeCacheController(
        policy: PreviewRefreshPolicy = .lastActiveOnly,
        ttl: TimeInterval = 600,
        clock: TestClock = TestClock()
    ) -> (SpaceController, MockWindowService, MockKeyboardService, PreviewRefreshDelegate) {
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            previewRefreshPolicy: policy,
            previewCacheTTL: ttl,
            clock: { clock.now }
        )
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        return (controller, windowService, keyboardService, delegate)
    }

    @Test("Disabling previews clears images and stops captures until re-enabled")
    func previewFeatureChoice() async throws {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: controller.spaceManager.activeSpaceID
        )
        windowSvc.capturedImages = [101: makeTestImage()]
        controller.prewarmWindowPreviews()
        #expect(await waitUntil { controller.windowPreviews.count == 1 })
        let requests = windowSvc.captureRequests.count
        controller.windowPreviewsEnabled = false
        #expect(controller.windowPreviews.isEmpty)
        controller.prewarmWindowPreviews()
        keyboardSvc.simulateEvent(.altTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(controller.windowPreviews.isEmpty)
        #expect(windowSvc.captureRequests.count == requests)
        keyboardSvc.simulateEvent(.escape)
        keyboardSvc.simulateEvent(.cmdRelease)
        controller.windowPreviewsEnabled = true
        controller.prewarmWindowPreviews()
        #expect(await waitUntil { controller.windowPreviews.count == 1 })
    }

    @Test("Hidden startup prewarm fills the cold preview cache")
    func hiddenStartupPrewarmFillsColdCache() async throws {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let firstSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let secondSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: firstSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: secondSpaceID
        )
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage()]

        controller.prewarmWindowPreviews()

        #expect(await waitUntil { controller.windowPreviews.count == 2 })
        #expect(Set(try #require(windowSvc.captureRequests.first)) == [101, 202])
        #expect(!controller.isSpaceManagerVisible)
        #expect(await delegate.overlayOpened.signalled(by: .now()) == .timedOut)
        #expect(await delegate.overlayUpdated.signalled(by: .now()) == .timedOut)

        let activeWindowID = try #require(
            controller.spaceManager.activeSpace.windows.first?.windowID
        )
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { windowSvc.captureRequests.count == 2 })
        #expect(Set(try #require(windowSvc.captureRequests.last)) == [activeWindowID],
                "The first overlay should reuse every prewarmed preview except the active window")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("Cached previews are served without re-capturing")
    func cachedPreviewsSkipCapture() async throws {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let spaceID = controller.spaceManager.spaces[0].id
        for windowID in [CGWindowID(101), 202, 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T\(windowID)"),
                toSpaceID: spaceID
            )
        }
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage(), 303: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 3 })
        keyboardSvc.simulateEvent(.escape)

        let frontWindowID = try #require(controller.spaceManager.activeSpace.windows.first?.windowID)
        let mark = windowSvc.captureRequests.count
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { requestedIDs(windowSvc, since: mark).contains(frontWindowID) })
        try? await Task.sleep(for: .seconds(0.2))
        #expect(requestedIDs(windowSvc, since: mark) == [frontWindowID],
                "Only the last active window should be re-captured")
        #expect(controller.windowPreviews.count == 3, "Cached previews must survive a partial refresh")
        keyboardSvc.simulateEvent(.escape)
    }

    /// A preview cached at the old size setting is the wrong resolution for the new one:
    /// enlarged, it would be upscaled for as long as the window kept its title (KHA-1067).
    @Test("Changing the preview size recaptures cached previews at the new size")
    func previewSizeChangeRecapturesCache() async throws {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let spaceID = controller.spaceManager.spaces[0].id
        for windowID in [CGWindowID(101), 202, 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T\(windowID)"),
                toSpaceID: spaceID
            )
        }
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage(), 303: makeTestImage()]
        let small = PreviewCaptureBudget(stageScale: 1.5, displaySizes: [])
        let large = PreviewCaptureBudget(stageScale: 4, displaySizes: [])
        controller.previewCaptureBudget = small

        controller.prewarmWindowPreviews()
        #expect(await waitUntil { controller.windowPreviews.count == 3 })

        controller.previewCaptureBudget = large
        let mark = windowSvc.captureRequests.count
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { requestedIDs(windowSvc, since: mark) == [101, 202, 303] },
                "Every preview captured at the old size must be recaptured")
        #expect(windowSvc.captureBudgets.first == small)
        #expect(windowSvc.captureBudgets.dropFirst(mark).allSatisfy { $0 == large })
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("A preview capture names the process each window is assigned to")
    func previewCaptureNamesAssignedOwners() async {
        let (controller, windowSvc, _, _) = makeCacheController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T", ownerPID: 42),
            toSpaceID: spaceID
        )
        windowSvc.capturedImages = [101: makeTestImage()]

        controller.prewarmWindowPreviews()

        #expect(await waitUntil { windowSvc.captureOwnerPIDs.first == [101: 42] })
    }

    @Test("An activation with nothing dirty captures nothing at all")
    func fullyCachedActivationIssuesNoCapture() async {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let activeSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: activeSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: otherSpaceID
        )
        controller.spaceManager.activateSpace(id: activeSpaceID)
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 2 })
        keyboardSvc.simulateEvent(.escape)

        // With the active space emptied there is no last-active window left to refresh.
        controller.spaceManager.removeWindow(windowID: 101, fromSpaceID: activeSpaceID)
        controller.spaceManager.activateSpace(id: activeSpaceID)
        let mark = windowSvc.captureRequests.count

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        try? await Task.sleep(for: .seconds(0.2))
        #expect(windowSvc.captureRequests.count == mark, "A fully cached activation must not enumerate or capture")
        #expect(controller.windowPreviews[202] != nil)
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("A title change forces a re-capture")
    func titleChangeForcesRecapture() async {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let activeSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: activeSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Inbox"),
            toSpaceID: otherSpaceID
        )
        controller.spaceManager.activateSpace(id: activeSpaceID)
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 2 })
        keyboardSvc.simulateEvent(.escape)

        controller.spaceManager.updateWindowTitle(windowID: 202, title: "Inbox (3)")
        let mark = windowSvc.captureRequests.count

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { requestedIDs(windowSvc, since: mark).contains(202) }, "A retitled window is stale")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("A resized window's preview is re-captured; an unchanged one is served from the cache")
    func resizeMakesPreviewStale() async {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let activeSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: activeSpaceID
        )
        for windowID in [CGWindowID(202), 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T\(windowID)"),
                toSpaceID: otherSpaceID
            )
            controller.recordWindowSize(windowID: windowID, size: CGSize(width: 800, height: 600))
        }
        controller.spaceManager.activateSpace(id: activeSpaceID)
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage(), 303: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 3 })
        keyboardSvc.simulateEvent(.escape)
        #expect(await waitUntil { !controller.isSpaceManagerVisible })

        controller.recordWindowSize(windowID: 202, size: CGSize(width: 1200, height: 600))
        controller.recordWindowSize(windowID: 303, size: CGSize(width: 800.4, height: 600))
        let mark = windowSvc.captureRequests.count

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { requestedIDs(windowSvc, since: mark).contains(202) }, "a resized window is stale")
        try? await Task.sleep(for: .seconds(0.2))
        #expect(!requestedIDs(windowSvc, since: mark).contains(303), "a sub-point difference is not a resize")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("Age alone does not recapture a preview at an overlay open")
    func ttlExpiryLeavesOpenAlone() async {
        let clock = TestClock()
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController(ttl: 60, clock: clock)
        let activeSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        for windowID in [CGWindowID(101), 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T\(windowID)"),
                toSpaceID: activeSpaceID
            )
        }
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: otherSpaceID
        )
        controller.spaceManager.activateSpace(id: activeSpaceID)
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage(), 303: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 3 })
        keyboardSvc.simulateEvent(.escape)
        let afterFirstOpen = windowSvc.captureRequests.count

        clock.advance(by: 61)

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        // The front window is always recaptured; wait for it, so a TTL refresh would have queued.
        #expect(await waitUntil { windowSvc.captureRequests[afterFirstOpen...].flatMap { $0 }.contains(101) })
        try? await Task.sleep(for: .seconds(0.3))
        let requested = windowSvc.captureRequests[afterFirstOpen...].flatMap { $0 }
        // 178 of 216 such captures replaced a card after the reveal, 8 of them visibly (KHA-1114).
        #expect(!requested.contains(303), "an expired preview swaps in after the reveal: \(requested)")
        #expect(!requested.contains(202), "nor one on another desktop: \(requested)")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("An expired preview stays visible until a valid arrival refresh replaces it")
    func expiredPreviewUsesStaleWhileRevalidate() async throws {
        let clock = TestClock()
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController(ttl: 60, clock: clock)
        let activeSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: activeSpaceID
        )
        // On the showing desktop but not in front, so only its age makes it stale.
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"),
            toSpaceID: activeSpaceID
        )
        _ = otherSpaceID
        controller.spaceManager.activateSpace(id: activeSpaceID)

        let staleImage = makeTestImage()
        windowSvc.capturedImages = [101: staleImage, 202: staleImage]
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews[202] === staleImage })
        keyboardSvc.simulateEvent(.escape)

        clock.advance(by: 61)
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeBlankWindowCaptureImage()]
        let expiredMark = windowSvc.captureRequests.count
        _ = controller.desktopDidChange()
        #expect(await waitUntil { requestedIDs(windowSvc, since: expiredMark).contains(202) })
        #expect(controller.windowPreviews[202] === staleImage,
                "A corrupt refresh must not evict the last good preview")

        let refreshedImage = makeTestImage()
        windowSvc.capturedImages = [101: makeTestImage(), 202: refreshedImage]
        // The blank capture may still be in flight, and a request for a window being captured is
        // dropped, so arrive again until one is taken.
        #expect(await waitUntil {
            _ = controller.desktopDidChange()
            return controller.windowPreviews[202] === refreshedImage
        }, "A failed refresh must leave the stale preview eligible for retry")
    }

    @Test("The all-previews policy re-captures every window")
    func allPolicyCapturesEveryWindow() async {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController(policy: .all)
        let spaceID = controller.spaceManager.spaces[0].id
        for windowID in [CGWindowID(101), 202, 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T\(windowID)"),
                toSpaceID: spaceID
            )
        }
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage(), 303: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 3 })
        keyboardSvc.simulateEvent(.escape)
        let mark = windowSvc.captureRequests.count

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { requestedIDs(windowSvc, since: mark) == [101, 202, 303] })
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("An overlay captures the selected card first, then its stage, then other stages")
    func capturesInPriorityOrder() async throws {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController(policy: .all)
        let activeSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 909, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Other"),
            toSpaceID: otherSpaceID
        )
        for windowID in [CGWindowID(101), 202, 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T\(windowID)"),
                toSpaceID: activeSpaceID
            )
        }
        controller.spaceManager.activateSpace(id: activeSpaceID)
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage(), 303: makeTestImage(), 909: makeTestImage()]

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { windowSvc.captureRequests.flatMap { $0 }.count == 4 })
        let selected = try #require(controller.overlaySpaceManager.spaces[controller.selectedSpaceIndex]
            .windows[safe: controller.selectedWindowIndex]?.windowID)
        // The window in use at the press goes first, on its own; then the rest by priority.
        #expect(windowSvc.captureRequests.first == [101])
        let rest = try #require(windowSvc.captureRequests.last)
        #expect(rest.first == selected)
        #expect(rest.last == 909, "a window on another stage comes last")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("Only the front window is captured before the reveal; the rest wait for it")
    func capturesWaitForOverlayReveal() async {
        let (controller, windowSvc, keyboardSvc, delegate) = makeCacheController()
        let spaceID = controller.spaceManager.spaces[0].id
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T\(windowID)"),
                toSpaceID: spaceID
            )
        }
        windowSvc.capturedImages = [101: makeTestImage(), 202: makeTestImage()]

        let requestedAtReveal = Locked<Set<CGWindowID>?>(nil)
        delegate.onOverlayOpened = { requestedAtReveal.set(Set(windowSvc.captureRequests.flatMap { $0 })) }

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews.count == 2 })

        // The window in use when the shortcut was pressed can only be captured now: focus has
        // not left it, so no background capture has seen its current content.
        let frontWindowID = controller.spaceManager.activeSpace.windows.first?.windowID
        #expect(requestedAtReveal.get().map { $0.isSubset(of: Set([frontWindowID].compactMap { $0 })) } == true,
                "Everything else must not compete with the reveal")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("Cmd+Option+Tab hold opens overlay in space mode")
    func cmdOptionTabHold() {
        let (controller, _, keyboardSvc) = makeController()
        controller.spaceManager.addFixtureDesktop()
        controller.spaceManager.activateSpace(id: controller.spaceManager.spaces[0].id)
        keyboardSvc.simulateEvent(.cmdOptionTabHold)
        #expect(controller.isSpaceManagerVisible)
        #expect(controller.selectedSpaceIndex == 1)
    }

    @Test("Overlay last-space shortcut selects the final stage")
    func overlayLastSpaceShortcut() {
        let (controller, _, keyboardSvc) = makeController()
        for _ in 0..<3 {
            controller.spaceManager.addFixtureDesktop()
        }

        keyboardSvc.simulateEvent(.cmdOptionTabHold)
        keyboardSvc.simulateEvent(.jumpToLastSpace)

        #expect(controller.isSpaceManagerVisible)
        #expect(controller.selectedSpaceIndex == controller.spaceManager.spaces.count - 1)
    }

    @Test("Escape discards")
    func escape() {
        let (controller, _, keyboardSvc) = makeController()
        let originalSpaceID = controller.spaceManager.activeSpaceID
        keyboardSvc.simulateEvent(.cmdTabHold)
        keyboardSvc.simulateEvent(.escape)
        #expect(!controller.isSpaceManagerVisible)
        #expect(controller.spaceManager.activeSpaceID == originalSpaceID)
    }

    // KHA-780: the transparent backdrop used to reveal the desktop by hiding every other app.
    @Test("Clicking away from the stages dismisses like Escape and commits nothing")
    func pointerDismissalDiscardsLikeEscape() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        let order = controller.spaceManager.spaces[0].windows.map(\.windowID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        controller.dismissOverlayFromPointer()
        #expect(!controller.isSpaceManagerVisible)

        keyboardSvc.simulateEvent(.cmdRelease)
        #expect(windowSvc.raisedWindowIDs.isEmpty)
        #expect(controller.spaceManager.activeSpaceID == spaceID)
        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == order)
    }

    @Test("Held Tab stops at the last window and a fresh press wraps")
    func tabCycle() {
        let (controller, _, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1) // starts at second window like native
        keyboardSvc.simulateEvent(.nextWindowRepeat)
        #expect(controller.selectedWindowIndex == 2)
        keyboardSvc.simulateEvent(.nextWindowRepeat)
        #expect(controller.selectedWindowIndex == 2) // held Tab stops at the end
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 0) // release and press Tab again
    }

    @Test("Scrolling steps the window selector within its stage and stops at the ends")
    func scrollStepsWindowWithinStage() {
        let (controller, _, _) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let otherSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 404, ownerBundleID: "com.d", ownerName: "D", windowTitle: "T4"), toSpaceID: otherSpaceID)
        controller.spaceManager.activateSpace(id: spaceID)

        controller.handleKeyEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)
        controller.stepWindowSelection(by: 1)
        #expect(controller.selectedWindowIndex == 2)
        controller.stepWindowSelection(by: 3)
        #expect(controller.selectedSpaceIndex == 0)
        #expect(controller.selectedWindowIndex == 2)
        controller.stepWindowSelection(by: -9)
        #expect(controller.selectedSpaceIndex == 0)
        #expect(controller.selectedWindowIndex == 0)

        // Like an arrow key, a scroll steps from the hovered card rather than the old cursor.
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 2)
        controller.stepWindowSelection(by: -1)
        #expect(controller.selectedWindowIndex == 1)
    }

    @Test("Scrolling steps the flat switcher's selector and stops at the ends")
    func scrollStepsAltTabSelection() {
        let (controller, _, _) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceID)

        controller.handleKeyEvent(.altTabHold)
        #expect(controller.altTabSelectionIndex == 1)
        controller.stepWindowSelection(by: 1)
        #expect(controller.altTabSelectionIndex == 2)
        controller.stepWindowSelection(by: 1)
        #expect(controller.altTabSelectionIndex == 2)
        controller.stepWindowSelection(by: -5)
        #expect(controller.altTabSelectionIndex == 0)
    }

    @Test("Left and right arrows preview a reorder and apply it only on commit")
    func reorderWindowWithinSpace() {
        let (controller, _, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)

        keyboardSvc.simulateEvent(.moveWindowRight)
        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [101, 202, 303])
        #expect(controller.overlaySpaceManager.spaces[0].windows.map(\.windowID) == [101, 303, 202])
        #expect(controller.selectedWindowIndex == 2)

        keyboardSvc.simulateEvent(.moveWindowRight)
        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [101, 202, 303])
        #expect(controller.selectedWindowIndex == 2)

        keyboardSvc.simulateEvent(.moveWindowLeft)
        keyboardSvc.simulateEvent(.moveWindowLeft)
        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [101, 202, 303])
        #expect(controller.overlaySpaceManager.spaces[0].windows.map(\.windowID) == [202, 101, 303])
        #expect(controller.selectedWindowIndex == 0)

        keyboardSvc.simulateEvent(.moveWindowLeft)
        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [101, 202, 303])
        #expect(controller.selectedWindowIndex == 0)

        keyboardSvc.simulateEvent(.cmdRelease)
        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [202, 101, 303])
    }

    @Test("Vim keys change the highlighted card without staging a window move")
    func vimKeysSelectWithoutMovingWindows() {
        let (controller, _, keyboardSvc) = makeController()
        let firstSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let secondSpaceID = controller.spaceManager.spaces[1].id
        for (windowID, spaceID) in [(101, firstSpaceID), (202, firstSpaceID),
                                     (303, secondSpaceID), (404, secondSpaceID)] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: CGWindowID(windowID), ownerBundleID: "com.test", ownerName: "Test", windowTitle: "\(windowID)"),
                toSpaceID: spaceID
            )
        }
        controller.spaceManager.activateSpace(id: firstSpaceID)
        let originalWindows = controller.spaceManager.spaces.map { $0.windows.map(\.windowID) }

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.selectedSpaceIndex == 0)
        #expect(controller.selectedWindowIndex == 1)
        keyboardSvc.simulateEvent(.selectLeft)
        #expect(controller.selectedWindowIndex == 0)
        keyboardSvc.simulateEvent(.selectRight)
        #expect(controller.selectedWindowIndex == 1)
        keyboardSvc.simulateEvent(.selectDown)
        #expect(controller.selectedSpaceIndex == 1)
        #expect(controller.selectedWindowIndex == 1)
        keyboardSvc.simulateEvent(.selectUp)
        #expect(controller.selectedSpaceIndex == 0)
        #expect(controller.selectedWindowIndex == 1)
        #expect(controller.overlaySpaceManager.spaces.map { $0.windows.map(\.windowID) } == originalWindows)

        keyboardSvc.simulateEvent(.cmdRelease)
        #expect(controller.spaceManager.spaces.map { Set($0.windows.map(\.windowID)) }
                == originalWindows.map(Set.init))
        #expect(controller.spaceManager.spaceContainingWindow(windowID: 202) == firstSpaceID)
    }

    @Test("Vertical card selection skips empty stages in its travel direction")
    func vimSelectionSkipsEmptyStages() {
        let (controller, _, keyboardSvc) = makeController()
        let firstSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        controller.spaceManager.addFixtureDesktop()
        let lastSpaceID = controller.spaceManager.spaces[2].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.test", ownerName: "Test", windowTitle: "First"),
            toSpaceID: firstSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.test", ownerName: "Test", windowTitle: "Last"),
            toSpaceID: lastSpaceID
        )
        controller.spaceManager.activateSpace(id: firstSpaceID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        controller.jumpToSpace(index: 1)
        keyboardSvc.simulateEvent(.selectDown)
        #expect(controller.selectedSpaceIndex == 2)
        controller.jumpToSpace(index: 1)
        keyboardSvc.simulateEvent(.selectUp)
        #expect(controller.selectedSpaceIndex == 0)
    }

    @Test("Escape discards pending stage-stack moves")
    func escapeDiscardsPendingStageStackMoves() {
        let (controller, _, keyboardSvc) = makeController()
        let firstSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: firstSpaceID
        )
        controller.spaceManager.activateSpace(id: firstSpaceID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        keyboardSvc.simulateEvent(.moveWindowDown)

        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [101])
        #expect(controller.overlaySpaceManager.spaces[1].windows.map(\.windowID) == [101])

        keyboardSvc.simulateEvent(.escape)

        #expect(controller.spaceManager.spaces[0].windows.map(\.windowID) == [101])
        #expect(controller.spaceManager.spaces[1].windows.isEmpty)
    }

    @Test("Command-Q quits the app owning the hovered preview")
    func pointerHoverSelectionTargetsQuit() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.hovered",
                ownerName: "Hovered",
                windowTitle: "Pointer target",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 202,
                ownerBundleID: "com.keyboard",
                ownerName: "Keyboard",
                windowTitle: "Keyboard target",
                ownerPID: 22
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 0)
        keyboardService.simulateEvent(.quitSelectedApp)

        #expect(windowService.terminatedPIDs == [11])
    }

    @Test("Command-W closes the hovered preview")
    func pointerHoverSelectionTargetsClose() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.hovered",
                ownerName: "Hovered",
                windowTitle: "Pointer target",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 202,
                ownerBundleID: "com.keyboard",
                ownerName: "Keyboard",
                windowTitle: "Keyboard target",
                ownerPID: 22
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 0)
        let sequenceBeforeClose = controller.overlayKeyboardInteractionSequence
        keyboardService.simulateEvent(.closeSelectedWindow)

        #expect(windowService.closedWindowIDs == [101])
        #expect(controller.overlayKeyboardInteractionSequence == sequenceBeforeClose,
                "An action uses hover without turning it into a navigation handoff")
    }

    @Test("Leaving a hovered preview restores the keyboard target for overlay commands")
    func pointerHoverExitRestoresKeyboardCommandTarget() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.hovered",
                ownerName: "Hovered",
                windowTitle: "Pointer target",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 202,
                ownerBundleID: "com.keyboard",
                ownerName: "Keyboard",
                windowTitle: "Keyboard target",
                ownerPID: 22
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 0)
        controller.updateOverlayPointerSelection(spaceIndex: nil, windowIndex: nil)
        keyboardService.simulateEvent(.quitSelectedApp)

        #expect(windowService.terminatedPIDs == [22])
    }

    @Test("An arrow promotes the hovered preview before moving the selection")
    func pointerHoverSelectionBecomesKeyboardSelectionForArrowCommand() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202, 303] {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "com.example.\(windowID)",
                    ownerName: "Window \(windowID)",
                    windowTitle: "Window \(windowID)"
                ),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 0)
        #expect(controller.selectedWindowIndex == 1, "Hover remains provisional")

        keyboardService.simulateEvent(.moveWindowRight)

        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [202, 101, 303])
        #expect(controller.selectedWindowIndex == 1, "The arrow starts from the promoted hover target")
    }

    @Test("Tab advances from the hovered preview and hands selection ownership to the keyboard")
    func tabAdvancesFromPointerHover() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202, 303, 404] {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "com.example.\(windowID)",
                    ownerName: "Window \(windowID)",
                    windowTitle: "Window \(windowID)"
                ),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabHold)
        controller.updateOverlayPointerSelection(spaceIndex: 0, windowIndex: 3)
        let sequenceBeforeTab = controller.overlayKeyboardInteractionSequence

        keyboardService.simulateEvent(.nextWindow)

        #expect(controller.selectedWindowIndex == 0, "Tab wraps from the hovered fourth window")
        #expect(controller.overlayKeyboardInteractionSequence == sequenceBeforeTab + 1)
    }

    @Test("Keyboard navigation takes ownership even when no window is hovered")
    func keyboardNavigationTakesPointerOwnershipWithoutHover() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.example.one",
                ownerName: "One",
                windowTitle: "One"
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        let sequenceBeforeNavigation = controller.overlayKeyboardInteractionSequence

        keyboardService.simulateEvent(.nextWindow)

        #expect(controller.overlayKeyboardInteractionSequence == sequenceBeforeNavigation + 1)
    }

    @Test("Held backward Tab stops at the first window and a fresh press wraps")
    func backwardTabCycle() {
        let (controller, _, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceID)

        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)
        keyboardSvc.simulateEvent(.previousWindowRepeat)
        #expect(controller.selectedWindowIndex == 0)
        keyboardSvc.simulateEvent(.previousWindowRepeat)
        #expect(controller.selectedWindowIndex == 0) // held backward stops at the first window
        keyboardSvc.simulateEvent(.previousWindow)
        #expect(controller.selectedWindowIndex == 2) // a fresh press still wraps
    }

    @Test("Quit keeps every window visible until process exit confirms removal")
    func quitSelectedApp() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2", ownerPID: 22),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T3", ownerPID: 22),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 404, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T4", ownerPID: 33),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(controller.selectedWindowIndex == 1)
        keyboardService.simulateEvent(.quitSelectedApp)

        #expect(windowService.terminatedPIDs == [22])
        #expect(controller.isSpaceManagerVisible)
        #expect(controller.spaceManager.activeSpace.windows.map(\.windowID) == [101, 202, 303, 404])
        #expect(controller.spaceManager.dormantWindowAssignments.isEmpty)
        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101, 202, 303, 404])
        #expect(controller.selectedWindowIndex == 1)

        keyboardService.simulateEvent(.cmdRelease)

        #expect(windowService.raisedWindowID == 202)
        #expect(windowService.frontedWindows == [FrontWindowRequest(windowID: 202, ownerPID: 22)])
    }

    @Test("A rejected quit leaves the selected app available")
    func rejectedQuitLeavesAppAvailable() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2", ownerPID: 22),
            toSpaceID: spaceID
        )
        windowService.terminateAppResult = false

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.quitSelectedApp)

        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101, 202])

        keyboardService.simulateEvent(.cmdRelease)

        #expect(windowService.raisedWindowID == 202)
        #expect(windowService.frontedWindows == [FrontWindowRequest(windowID: 202, ownerPID: 22)])
    }

    // KHA-1045. Admitting one unknown window swept every app's AX windows on the main queue.
    // Only its owner's answer bears on it, so only its owner is asked.
    @Test("Activating an unknown window asks only its owner's Accessibility")
    func unknownWindowActivationAsksOnlyItsOwner() {
        let (controller, windowService, _) = makeController()
        windowService.windowList = [
            WindowInfo(windowID: 555, ownerBundleID: "com.x", ownerName: "X", ownerPID: 77,
                       title: "New", bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
                       isOnScreen: true),
            WindowInfo(windowID: 666, ownerBundleID: "com.y", ownerName: "Y", ownerPID: 88,
                       title: "Other", bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
                       isOnScreen: true),
        ]

        controller.recordWindowActivation(windowID: 555)

        #expect(controller.spaceManager.activeSpace.windows.map(\.windowID) == [555])
        #expect(windowService.listWindowsCount == 0)
        #expect(windowService.scopedListRequests == [[77]])
    }

    @Test("Ordinary activation does not manufacture a quit outcome")
    func activationDoesNotResolvePendingQuit() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2", ownerPID: 22),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.quitSelectedApp)
        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101, 202])

        controller.recordWindowActivation(windowID: 202)

        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [202, 101])
    }

    @Test("Process exit releases termination state before its PID can be reused")
    func processExitResolvesPendingQuit() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2", ownerPID: 22),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.quitSelectedApp)
        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101, 202])

        _ = controller.spaceManager.removeAllWindows(forOwnerPID: 22)
        controller.recordAppTermination(ownerPID: 22)
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3", ownerPID: 22),
            toSpaceID: spaceID
        )

        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101, 303])
    }

    @Test("Quit does nothing when the space has no windows")
    func quitSelectedAppWithoutSelection() {
        let (_, windowService, keyboardService) = makeController()

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.quitSelectedApp)

        #expect(windowService.terminatedPIDs.isEmpty)
    }

    @Test("Close keeps the selected window until its destruction notification")
    func closeSelectedWindow() async {
        let (controller, windowService, keyboardService) = makeController()
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2", ownerPID: 22),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(controller.selectedWindowIndex == 1)
        keyboardService.simulateEvent(.closeSelectedWindow)

        #expect(windowService.closedWindowIDs == [202])
        #expect(windowService.terminatedPIDs.isEmpty)
        #expect(controller.isSpaceManagerVisible)
        #expect(controller.spaceManager.activeSpace.windows.map(\.windowID) == [101, 202])
        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101, 202])
        #expect(controller.selectedWindowIndex == 1)

        controller.recordWindowDestruction(windowID: 202)

        #expect(controller.spaceManager.activeSpace.windows.map(\.windowID) == [101])
        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101])
        #expect(controller.selectedWindowIndex == 0)
        #expect(await delegate.overlayUpdated.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { delegate.overlayWindowIDSets.last == [101] })
    }

    @Test("Close does nothing when the space has no windows")
    func closeSelectedWindowWithoutSelection() {
        let (_, windowService, keyboardService) = makeController()

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.closeSelectedWindow)

        #expect(windowService.closedWindowIDs.isEmpty)
    }

    @Test("A rejected close keeps the selected window in the overlay")
    func rejectedCloseSelectedWindowKeepsAssignment() {
        let (controller, windowService, keyboardService) = makeController()
        windowService.closeWindowResult = false
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.closeSelectedWindow)

        #expect(controller.spaceManager.activeSpace.windows.map(\.windowID) == [101])
        #expect(controller.overlaySpaceManager.activeSpace.windows.map(\.windowID) == [101])
        #expect(controller.selectedWindowIndex == 0)
    }

    @Test("Confirmation yields the overlay but modifier release still commits staged moves")
    func confirmationYieldPreservesStagedTransaction() {
        let (controller, windowService, keyboardService) = makeController()
        let sourceSpaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addFixtureDesktop()
        let destinationSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.activateSpace(id: sourceSpaceID)
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "Unsaved",
                ownerPID: 11
            ),
            toSpaceID: sourceSpaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.moveWindowDown)
        keyboardService.simulateEvent(.closeSelectedWindow)

        #expect(controller.spaceManager.spaceContainingWindow(windowID: 101) == sourceSpaceID)
        #expect(controller.overlaySpaceManager.spaceContainingWindow(windowID: 101) == destinationSpaceID)

        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(!controller.isSpaceManagerVisible)
        #expect(controller.isOverlaySessionYielded)
        #expect(windowService.frontedWindows == [FrontWindowRequest(windowID: 909, ownerPID: 11)])
        #expect(controller.overlaySpaceManager.spaceContainingWindow(windowID: 101) == destinationSpaceID)

        keyboardService.simulateEvent(.cmdRelease)

        #expect(!controller.isOverlaySessionYielded)
        #expect(controller.spaceManager.spaceContainingWindow(windowID: 101) == destinationSpaceID)
        #expect(windowService.frontedWindows == [FrontWindowRequest(windowID: 909, ownerPID: 11)],
                "Release must not replace the confirmation focus with the overlay selection")
    }

    @Test("A save prompt that arrives before the app answers the close still yields the overlay")
    func promptBeforeCloseAnswerYieldsOverlay() {
        let (controller, windowService, keyboardService) = makeControllerShowingWindows([101])
        windowService.holdsCloseAnswers = true

        keyboardService.simulateEvent(.closeSelectedWindow)
        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(!controller.isSpaceManagerVisible)
        #expect(controller.isOverlaySessionYielded)
    }

    @Test("A new window from an app that refused a close does not yield the overlay")
    func refusedCloseExpectsNoPrompt() {
        let (controller, windowService, keyboardService) = makeControllerShowingWindows([101])
        windowService.closeWindowResult = false

        keyboardService.simulateEvent(.closeSelectedWindow)
        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(controller.isSpaceManagerVisible)
    }

    @Test("Closing a window twice, both refused, does not leave the overlay expecting a prompt")
    func repeatedRefusedCloseExpectsNoPrompt() {
        let (controller, windowService, keyboardService) = makeControllerShowingWindows([101])
        windowService.closeWindowResult = false
        windowService.holdsCloseAnswers = true

        keyboardService.simulateEvent(.closeSelectedWindow)
        keyboardService.simulateEvent(.closeSelectedWindow)
        windowService.answerHeldCloses()
        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(controller.isSpaceManagerVisible)
    }

    @Test("A refused close leaves the app's earlier quit able to show its save prompt")
    func refusedCloseKeepsEarlierQuit() {
        let (controller, windowService, keyboardService) = makeControllerShowingWindows([101])
        windowService.closeWindowResult = false

        keyboardService.simulateEvent(.quitSelectedApp)
        keyboardService.simulateEvent(.closeSelectedWindow)
        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(controller.isOverlaySessionYielded)
    }

    private func makeControllerShowingWindows(
        _ windowIDs: [CGWindowID]
    ) -> (SpaceController, MockWindowService, MockKeyboardService) {
        let (controller, windowService, keyboardService) = makeController()
        for windowID in windowIDs {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.a", ownerName: "A",
                            windowTitle: "Unsaved", ownerPID: 11),
                toSpaceID: controller.spaceManager.activeSpaceID
            )
        }
        keyboardService.simulateEvent(.cmdTabHold)
        return (controller, windowService, keyboardService)
    }

    @Test("Attention from an unrelated app does not yield the overlay")
    func unrelatedAttentionDoesNotYieldOverlay() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "Unsaved",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.quitSelectedApp)
        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 22)

        #expect(controller.isSpaceManagerVisible)
        #expect(!controller.isOverlaySessionYielded)
    }

    @Test("The source window refocusing after a request is not mistaken for confirmation")
    func sourceWindowFocusDoesNotYieldOverlay() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "Unsaved",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.closeSelectedWindow)
        controller.recordOverlayActionAttention(windowID: 101, ownerPID: 11)

        #expect(controller.isSpaceManagerVisible)

        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(!controller.isSpaceManagerVisible)
        #expect(controller.isOverlaySessionYielded)
    }

    @Test("Confirmation arriving after modifier release still takes focus")
    func lateConfirmationStillTakesFocus() {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "Unsaved",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.quitSelectedApp)
        keyboardService.simulateEvent(.cmdRelease)
        controller.recordOverlayActionAttention(windowID: 909, ownerPID: 11)

        #expect(!controller.isOverlaySessionYielded)
        #expect(windowService.frontedWindows.last == FrontWindowRequest(windowID: 909, ownerPID: 11))
        #expect(windowService.raisedWindowID == 909)
    }

    @Test("A quit app's windows leave the open overlay and pull the selection back in range")
    func liveWindowRemovalRefreshesOpenOverlay() async {
        let (controller, _, keyboardService) = makeController()
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let spaceID = controller.spaceManager.activeSpaceID
        for (windowID, pid) in [(CGWindowID(101), pid_t(11)), (202, 22), (303, 22)] {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "com.a",
                    ownerName: "A",
                    windowTitle: "T\(windowID)",
                    ownerPID: pid
                ),
                toSpaceID: spaceID
            )
        }
        keyboardService.simulateEvent(.cmdTabHold)
        keyboardService.simulateEvent(.nextWindow)
        #expect(controller.selectedWindowIndex == 2)
        // The refresh is for an overlay on screen; before the reveal there is nothing to redraw.
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)

        _ = controller.spaceManager.makeWindowsDormant(forOwnerPID: 22)
        controller.handleLiveWindowsRemoved()

        #expect(controller.selectedWindowIndex == 0)
        #expect(await delegate.overlayUpdated.signalled(by: .now() + livenessTimeout) == .success)
    }

    @Test("Removing the last window leaves the selection at zero rather than negative")
    func liveWindowRemovalOfEveryWindow() {
        let (controller, _, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.a",
                ownerName: "A",
                windowTitle: "T1",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )
        keyboardService.simulateEvent(.cmdTabHold)

        _ = controller.spaceManager.makeWindowsDormant(forOwnerPID: 11)
        controller.handleLiveWindowsRemoved()

        #expect(controller.selectedWindowIndex == 0)
    }

    /// G1, D1, G2, L1 — the interleaved layout the cycle has to survive, since the two
    /// same-app windows are not adjacent in the space's MRU.
    private func makeInterleavedAppCycleController()
        -> (SpaceController, MockWindowService, MockKeyboardService) {
        let (controller, windowService, keyboardService) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        for (windowID, bundleID) in [
            (CGWindowID(101), "com.example.Terminal"),
            (202, "com.example.Browser"),
            (303, "com.example.Terminal"),
            (404, "com.example.Tracker"),
        ] as [(CGWindowID, String)] {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: bundleID,
                    ownerName: bundleID,
                    windowTitle: "Window \(windowID)"
                ),
                toSpaceID: spaceID
            )
        }
        return (controller, windowService, keyboardService)
    }

    private func activeWindowIDs(_ controller: SpaceController) -> [CGWindowID] {
        controller.spaceManager.activeSpace.windows.map(\.windowID)
    }

    /// The window server can accept a same-process front request while leaving the source
    /// window focused. The optimistic MRU write must not make the next discrete press walk back
    /// to that source; until the target is confirmed, another press retries the same target.
    @Test("An unconfirmed same-app Command-Tab retries its target")
    func unconfirmedSameAppCommandTabRetriesTarget() {
        let focusedWindowID = Locked<CGWindowID?>(101)
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22_502, focusedWindowID.get()) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "company.thebrowser.dia",
                    ownerName: "Dia",
                    windowTitle: windowID == 101 ? "DevTools" : "Browser",
                    ownerPID: 22_502
                ),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        // The delayed focus report still names DevTools: the requested Browser window did not
        // take focus, even though the window-server request itself returned success.
        controller.recordWindowActivation(windowID: 101)
        keyboardService.simulateEvent(.cmdTabTap)

        #expect(windowService.frontedWindows.map(\.windowID) == [202, 202])
    }

    @Test("A missed same-app focus is retried without another shortcut")
    func missedAppWindowFocusRetriesAutomatically() {
        // Dia can update AXFocusedWindow to the requested browser window even while DevTools
        // remains visibly in front. The window server's front-to-back order is the outcome.
        let focusedWindowID = Locked<CGWindowID?>(202)
        let windowService = MockWindowService()
        windowService.visibleFrontWindowID = 101
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22_502, focusedWindowID.get()) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(
                    windowID: windowID,
                    ownerBundleID: "company.thebrowser.dia",
                    ownerName: "Dia",
                    windowTitle: windowID == 101 ? "DevTools" : "Browser",
                    ownerPID: 22_502
                ),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())

        #expect(windowService.frontedWindows.map(\.windowID) == [202, 202])
        windowService.visibleFrontWindowID = 202
        #expect(controller.verifyPendingFocusDelivery())
        keyboardService.simulateEvent(.cmdTabTap)
        #expect(windowService.frontedWindows.map(\.windowID) == [202, 202, 101])
    }

    @Test("A same-app switch is not resent while the app is still handling the first raise")
    func sameAppSwitchWaitsForTheRaiseBeforeResending() {
        let windowService = MockWindowService()
        windowService.visibleFrontWindowID = 101
        windowService.holdsDeferredRaises = true
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(82_266, nil) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "com.apple.mail",
                            ownerName: "Mail", windowTitle: "Mail \(windowID)", ownerPID: 82_266),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())
        #expect(windowService.frontedWindows.map(\.windowID) == [202])

        windowService.visibleFrontWindowID = 202
        windowService.runHeldRaises()
        #expect(controller.verifyPendingFocusDelivery())
        #expect(!controller.verifyPendingFocusDelivery())
        #expect(windowService.frontedWindows.map(\.windowID) == [202])
        #expect(controller.spaceManager.activeSpace.windows.first?.windowID == 202)
    }

    @Test("A visibly front app window wins over a stale Accessibility focus answer")
    func visibleAppWindowConfirmsDespiteStaleAccessibilityFocus() {
        let windowService = MockWindowService()
        windowService.visibleFrontWindowID = 202
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22_502, 101) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "company.thebrowser.dia",
                            ownerName: "Dia", windowTitle: "Dia \(windowID)", ownerPID: 22_502),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())

        #expect(!controller.verifyPendingFocusDelivery())
        #expect(windowService.frontedWindows.map(\.windowID) == [202])
    }

    @Test("A thin untitled strip of the same app above the focused window still confirms the switch")
    func thinSameAppStripAboveFocusedWindowConfirms() {
        let windowService = MockWindowService()
        windowService.focusObservation = WindowFocusObservation(
            frontmostApplicationPID: 22_502,
            axFocusedWindowID: 202,
            visibleWindows: [
                WindowZOrderEntry(orderIndex: 0, windowID: 119_680, layer: 0, alpha: 1,
                                  bounds: CGRect(x: 1_925, y: 0, width: 2_560, height: 32),
                                  title: ""),
                WindowZOrderEntry(orderIndex: 8, windowID: 202, layer: 0, alpha: 1,
                                  bounds: CGRect(x: 1_925, y: 32, width: 1_280, height: 900),
                                  title: "Dia 202"),
            ]
        )
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22_502, 202) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "company.thebrowser.dia",
                            ownerName: "Dia", windowTitle: "Dia \(windowID)", ownerPID: 22_502),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())

        #expect(!controller.verifyPendingFocusDelivery())
        #expect(windowService.frontedWindows.map(\.windowID) == [202])
    }

    private func makeSafariAndTwoDiaWindowsController(
        windowService: MockWindowService,
        keyboardService: MockKeyboardService
    ) -> SpaceController {
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22_502, 202) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for (windowID, bundleID, ownerPID) in [
            (101, "com.apple.Safari", 4_217),
            (202, "company.thebrowser.dia", 22_502),
            (303, "company.thebrowser.dia", 22_502),
        ] as [(CGWindowID, String, pid_t)] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: bundleID, ownerName: bundleID,
                            windowTitle: "Window \(windowID)", ownerPID: ownerPID),
                toSpaceID: spaceID
            )
        }
        return controller
    }

    @Test("A window-order guess at the app's focus does not displace the window Command-Tab confirmed")
    func inferredSameAppActivationKeepsConfirmedDelivery() {
        let windowService = MockWindowService()
        windowService.visibleFrontWindowID = 202
        let keyboardService = MockKeyboardService()
        let controller = makeSafariAndTwoDiaWindowsController(
            windowService: windowService,
            keyboardService: keyboardService
        )

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())
        controller.recordWindowActivation(windowID: 303, evidence: .inferredFromWindowOrder)

        #expect(activeWindowIDs(controller) == [202, 101, 303])
    }

    @Test("A reported focus on another window of the app still takes the MRU head after Command-Tab")
    func reportedSameAppActivationAfterConfirmedDeliveryIsRecorded() {
        let windowService = MockWindowService()
        windowService.visibleFrontWindowID = 202
        let keyboardService = MockKeyboardService()
        let controller = makeSafariAndTwoDiaWindowsController(
            windowService: windowService,
            keyboardService: keyboardService
        )

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())
        controller.recordWindowActivation(windowID: 303, evidence: .observed)

        #expect(activeWindowIDs(controller) == [303, 202, 101])
    }

    @Test("A window-order guess still credits an app Debut has no accepted focus in")
    func inferredActivationOfAnotherAppIsRecorded() {
        let windowService = MockWindowService()
        windowService.visibleFrontWindowID = 202
        let keyboardService = MockKeyboardService()
        let controller = makeSafariAndTwoDiaWindowsController(
            windowService: windowService,
            keyboardService: keyboardService
        )

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())
        controller.recordWindowActivation(windowID: 101, evidence: .inferredFromWindowOrder)

        #expect(activeWindowIDs(controller) == [101, 202, 303])
    }

    @Test("Production focus verification works without an injected test probe")
    func productionFocusVerificationUsesWindowService() {
        let windowService = MockWindowService()
        windowService.frontmostPID = 22_502
        windowService.visibleFrontWindowID = 101
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "company.thebrowser.dia",
                            ownerName: "Dia", windowTitle: "Dia \(windowID)", ownerPID: 22_502),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())

        #expect(windowService.frontedWindows.map(\.windowID) == [202, 202])
    }

    /// Every Accessibility message waits for the owning app, and an app that was just fronted
    /// answers only once its own activation work is done: Dia took ~85ms per raise, Codex up to
    /// 577ms. The overlay's fade is queued behind the commit, so the commit may front the window
    /// but must not wait on the app (KHA-856).
    @Test("A focus commit fronts the window at once and leaves the raise to run off the caller")
    func focusCommitDefersAccessibilityRaise() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DebutCycleDiagnostics-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let reporter = DiagnosticReporter(directory: directory)
        let windowService = MockWindowService()
        windowService.frontWindowDeliveryTrace = FrontWindowDeliveryTrace(
            accepted: true,
            processSerialNumberStatus: 0,
            frontRequestStatus: 0,
            keyWindowEventStatus: 0,
            frontProcessSymbolResolved: true,
            processSerialNumberSymbolResolved: true,
            keyWindowEventSymbolResolved: true
        )
        windowService.focusObservation = WindowFocusObservation(
            frontmostApplicationPID: 22_502,
            axFocusedWindowID: 202,
            visibleWindows: [
                WindowZOrderEntry(
                    orderIndex: 3,
                    windowID: 202,
                    layer: 0,
                    alpha: 1,
                    bounds: CGRect(x: 0, y: 0, width: 2_333, height: 1_440),
                    title: "Browser"
                ),
                WindowZOrderEntry(
                    orderIndex: 4,
                    windowID: 101,
                    layer: 0,
                    alpha: 1,
                    bounds: CGRect(x: 1_347, y: 0, width: 1_213, height: 1_440),
                    title: "Developer Tools"
                ),
            ]
        )
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryVerificationDelay: 60,
            diagnosticReporter: reporter
        )
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "company.thebrowser.dia",
                        ownerName: "Dia", windowTitle: "Developer Tools", ownerPID: 22_502),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "company.thebrowser.dia",
                        ownerName: "Dia", windowTitle: "Browser", ownerPID: 22_502),
            toSpaceID: spaceID
        )

        windowService.holdsDeferredRaises = true
        keyboardService.simulateEvent(.cmdTabTap)

        #expect(windowService.frontedWindows.map(\.windowID) == [202])
        #expect(windowService.raisedWindowIDs.isEmpty)
        #expect(windowService.keyedWindowIDs.isEmpty)
        #expect(windowService.focusObservationCount == 0)

        windowService.runHeldRaises()
        reporter.flush()

        #expect(windowService.raisedWindowIDs == [202])
        #expect(windowService.keyedWindowIDs == [202])
        let data = try Data(contentsOf: directory.appendingPathComponent("diagnostic.json"))
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let events = try #require(object["events"] as? [[String: String]])
        let actionEvent = events.last(where: { $0["event"] == "window_focus_delivery_action" })
        let action = try #require(actionEvent)
        #expect(action["frontRequestAccepted"] == "true")
        #expect(action["frontRequestStatus"] == "0")
        #expect(action["keyWindowEventStatus"] == "0")
        #expect(action["raiseAccepted"] == "true")
    }

    @Test("A front request overtaken before its raise runs never makes its window key")
    func supersededKeyWindowRequestIsDropped() {
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.apple.mail",
                        ownerName: "Mail", windowTitle: "Inbox", ownerPID: 301),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "company.thebrowser.dia",
                        ownerName: "Dia", windowTitle: "Browser", ownerPID: 302),
            toSpaceID: spaceID
        )

        windowService.holdsDeferredRaises = true
        keyboardService.simulateEvent(.cmdTabTap)
        keyboardService.simulateEvent(.cmdTabTap)
        windowService.runHeldRaises()

        #expect(windowService.frontedWindows.count == 2)
        #expect(windowService.raisedWindowIDs.count == 2)
        #expect(windowService.keyedWindowIDs == [windowService.frontedWindows[1].windowID])
    }

    /// Cross-application switching has the same optimistic-write failure. Its existing PID
    /// verification sees the miss, so the next tap must retry the failed target rather than
    /// choosing the source from the now-fictional MRU head.
    @Test("A Command-Tab target not taken is retried on the next tap")
    func unconfirmedCommandTabRetriesTarget() {
        // A background app retains its own AX-focused window. The exact window can therefore
        // look right even while the source process is still globally frontmost.
        let focusedWindowID = Locked<CGWindowID?>(202)
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(11, focusedWindowID.get()) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.example.Source",
                ownerName: "Source",
                windowTitle: "Source",
                ownerPID: 11
            ),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(
                windowID: 202,
                ownerBundleID: "com.example.Target",
                ownerName: "Target",
                windowTitle: "Target",
                ownerPID: 22
            ),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())
        keyboardService.simulateEvent(.cmdTabTap)

        #expect(windowService.frontedWindows.map(\.windowID) == [202, 202, 202])
    }

    /// Across processes, global frontmost identity is authoritative. Some apps keep reporting a
    /// remembered window on another desktop, so requiring an exact AX match here would turn a
    /// successful Command-Tab into a false failure and undo KHA-665's attribution fix.
    @Test("Command-Tab accepts the target process despite a stale exact-window answer")
    func commandTabAcceptsTargetProcessWithStaleWindowProbe() {
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22, 999) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.source", ownerName: "Source",
                        windowTitle: "Source", ownerPID: 11),
            toSpaceID: spaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.target", ownerName: "Target",
                        windowTitle: "Target", ownerPID: 22),
            toSpaceID: spaceID
        )

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())

        #expect(!controller.verifyPendingFocusDelivery())
        #expect(windowService.frontedWindows.map(\.windowID) == [202])
    }

    @Test("Two missed focus deliveries restore the window that remained focused")
    func repeatedFocusDeliveryFailureRestoresSourceMRU() {
        let windowService = MockWindowService()
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused },
            focusDeliveryProbe: { _, completion in completion(22_502, 101) },
            focusDeliveryVerificationDelay: 60
        )
        let spaceID = controller.spaceManager.activeSpaceID
        for windowID in [CGWindowID(101), 202] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: windowID, ownerBundleID: "company.thebrowser.dia",
                            ownerName: "Dia", windowTitle: "Dia \(windowID)", ownerPID: 22_502),
                toSpaceID: spaceID
            )
        }

        keyboardService.simulateEvent(.cmdTabTap)
        #expect(controller.verifyPendingFocusDelivery())
        #expect(controller.verifyPendingFocusDelivery())

        #expect(activeWindowIDs(controller) == [101, 202])
        #expect(!controller.verifyPendingFocusDelivery())

        // The failed request no longer owns later focus reports. A real click on the source
        // must stay credited to the source instead of being rewritten to the failed target.
        controller.recordWindowActivation(windowID: 101)
        #expect(activeWindowIDs(controller) == [101, 202])
    }

    @Test("MRU: recordWindowActivation brings to front")
    func mruTracking() {
        let (controller, _, _) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 303, ownerBundleID: "com.c", ownerName: "C", windowTitle: "T3"), toSpaceID: spaceID)

        controller.recordWindowActivation(windowID: 303)
        controller.recordWindowActivation(windowID: 101)

        let windowIDs = controller.spaceManager.activeSpace.windows.map(\.windowID)
        #expect(windowIDs == [101, 303, 202])
    }

    @Test("Onboarding practice requires a committed overlay and verified front process")
    func onboardingPracticeVerification() {
        let (controller, windows, _) = makeController()
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Practice", ownerPID: 4242),
            toSpaceID: controller.spaceManager.activeSpaceID)
        var practiced: [OnboardingPractice] = []
        controller.onPracticeVerified = { practiced.append($0) }
        controller.handleKeyEvent(.cmdTabHold)
        #expect(practiced.isEmpty)
        controller.commitOverlaySelection(spaceIndex: 0, windowIndex: 0)
        windows.frontmostPID = 11
        #expect(controller.verifyPendingFront() == false)
        #expect(practiced.isEmpty)
        controller.handleKeyEvent(.cmdTabHold)
        controller.commitOverlaySelection(spaceIndex: 0, windowIndex: 0)
        windows.frontmostPID = 4242
        #expect(controller.verifyPendingFront() == true)
        #expect(practiced == [.workspace])
        controller.verifyPendingFront()
        #expect(practiced == [.workspace])
        controller.handleKeyEvent(.altTabHold)
        controller.commitAltTabSelection(index: 0)
        #expect(controller.verifyPendingFront() == true)
        #expect(practiced == [.workspace, .allWindows])
    }

    @Test("An unverifiable practice attempt cannot credit a later unrelated focus")
    func unknownPracticeCannotLeak() {
        let (controller, windows, _) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "Practice", ownerPID: 4242), toSpaceID: spaceID)
        var practiced = false
        controller.onPracticeVerified = { _ in practiced = true }
        controller.handleKeyEvent(.cmdTabHold)
        controller.commitOverlaySelection(spaceIndex: 0, windowIndex: 0)
        windows.frontmostPID = nil
        #expect(controller.verifyPendingFront() == nil)
        controller.switchToSpace(id: spaceID, raiseWindowID: 202)
        windows.frontmostPID = 4242
        #expect(controller.verifyPendingFront() == true)
        #expect(!practiced)
    }

    // MARK: - Front verification

    /// The window server accepts a front request and reports success whether or not the app comes
    /// forward, so the return value alone cannot tell a working switch from a dead one. These
    /// cover the only check that can: reading back who is actually in front afterwards.
    private func makeFrontedController() -> (SpaceController, MockWindowService) {
        let (controller, windowService, _) = makeController()
        let spaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B",
                        windowTitle: "T2", ownerPID: 4242),
            toSpaceID: spaceID
        )
        controller.switchToSpace(id: spaceID, raiseWindowID: 202)
        return (controller, windowService)
    }

    @Test("A front request the window server took but did not honour is caught")
    func unhonouredFrontIsCaught() {
        let (controller, windowService) = makeFrontedController()
        windowService.frontmostPID = 11

        #expect(controller.verifyPendingFront() == false)
    }

    @Test("A front request that landed is not reported as a failure")
    func honouredFrontIsNotCaught() {
        let (controller, windowService) = makeFrontedController()
        windowService.frontmostPID = 4242

        #expect(controller.verifyPendingFront() == true)
    }

    @Test("There is nothing to verify when no window was fronted")
    func noFrontRequestVerifiesNothing() {
        let (controller, _, _) = makeController()

        #expect(controller.verifyPendingFront() == nil)
    }

    @Test("A front request is verified once")
    func frontRequestIsVerifiedOnce() {
        let (controller, windowService) = makeFrontedController()
        windowService.frontmostPID = 11

        #expect(controller.verifyPendingFront() == false)
        #expect(controller.verifyPendingFront() == nil)
    }

    // MARK: - Focus attribution

    /// Two windows of one app, one per space, as the reported Dia case had them.
    private func makeSameAppTwoSpaceController(
        clock: TestClock
    ) -> (SpaceController, UUID, UUID) {
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: MockKeyboardService(),
            focusedWindowSnapshotProvider: { .unfocused },
            clock: { clock.now }
        )
        let spaceAID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let spaceBID = controller.spaceManager.spaces[1].id

        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 888, ownerBundleID: "com.other", ownerName: "Other",
                        windowTitle: "Other A", ownerPID: 11),
            toSpaceID: spaceAID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 4794, ownerBundleID: "com.dia", ownerName: "Dia",
                        windowTitle: "Dia A", ownerPID: 40694),
            toSpaceID: spaceAID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 4795, ownerBundleID: "com.dia", ownerName: "Dia",
                        windowTitle: "Dia B", ownerPID: 40694),
            toSpaceID: spaceBID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 999, ownerBundleID: "com.other", ownerName: "Other",
                        windowTitle: "Other B", ownerPID: 11),
            toSpaceID: spaceBID
        )

        // Put both spaces in a state a wrong credit would visibly disturb: the app's window is
        // second in each, so it reaching the head is evidence of an activation rather than the
        // order it was added in.
        controller.spaceManager.activateSpace(id: spaceAID)
        controller.recordWindowActivation(windowID: 999)
        controller.recordWindowActivation(windowID: 888)
        return (controller, spaceAID, spaceBID)
    }

    // Fronting a process makes macOS report focus on *a* window of that app, not necessarily
    // the one that was named. For a multi-window app it regularly names one on another space,
    // and read literally that is a user activation of a window the user never touched: it takes
    // the MRU head, so the next Option-Tab offers a window on a space they were never on.
    @Test("A same-app focus report is credited to the window Debut asked for")
    func focusReportForAnotherWindowIsCreditedToTheRequestedWindow() {
        let clock = TestClock()
        let (controller, spaceAID, spaceBID) = makeSameAppTwoSpaceController(clock: clock)

        controller.switchToSpace(id: spaceAID, raiseWindowID: 4794)
        controller.recordWindowActivation(windowID: 4795)

        let spaceA = controller.spaceManager.allSpaces.first { $0.id == spaceAID }
        let spaceB = controller.spaceManager.allSpaces.first { $0.id == spaceBID }
        #expect(spaceA?.windows.map(\.windowID) == [4794, 888])
        #expect(spaceB?.windows.map(\.windowID) == [999, 4795])
    }

    // The correction is one-shot. A genuine later move between the app's own windows is a real
    // user choice and has to be recorded as itself.
    @Test("Only the first focus report after a request is re-credited")
    func onlyTheFirstFocusReportIsReattributed() {
        let clock = TestClock()
        let (controller, spaceAID, spaceBID) = makeSameAppTwoSpaceController(clock: clock)

        controller.switchToSpace(id: spaceAID, raiseWindowID: 4794)
        controller.recordWindowActivation(windowID: 4795)
        controller.recordWindowActivation(windowID: 4795)

        let spaceB = controller.spaceManager.allSpaces.first { $0.id == spaceBID }
        #expect(spaceB?.windows.map(\.windowID) == [4795, 999])
    }

    // Fronting a window that is already focused produces no report to consume the request, so
    // the request has to lapse on its own or it would misread a later click as Debut's own.
    @Test("A focus request stops applying once it goes stale")
    func staleFocusRequestStopsApplying() {
        let clock = TestClock()
        let (controller, spaceAID, spaceBID) = makeSameAppTwoSpaceController(clock: clock)

        controller.switchToSpace(id: spaceAID, raiseWindowID: 4794)
        clock.advance(by: 5)
        controller.recordWindowActivation(windowID: 4795)

        let spaceB = controller.spaceManager.allSpaces.first { $0.id == spaceBID }
        #expect(spaceB?.windows.map(\.windowID) == [4795, 999])
    }

    @Test("A focus report from another app is credited as reported")
    func focusReportFromAnotherAppIsCreditedAsReported() {
        let clock = TestClock()
        let (controller, spaceAID, spaceBID) = makeSameAppTwoSpaceController(clock: clock)

        controller.switchToSpace(id: spaceAID, raiseWindowID: 4794)
        controller.recordWindowActivation(windowID: 999)
        controller.recordWindowActivation(windowID: 4795)

        let spaceB = controller.spaceManager.allSpaces.first { $0.id == spaceBID }
        #expect(spaceB?.windows.map(\.windowID) == [4795, 999])
    }

    // Activation is the one path that admits a window without consulting the exclusion list:
    // discovery filters its snapshots, but the focus callback carries a bare window ID and the
    // controller resolved the owner from an unfiltered window list. That is how an excluded
    // Finder window reached a space at all.
    @Test("Activation does not admit a window belonging to an excluded app")
    func activationRefusesExcludedWindow() {
        let (controller, windowService, _) = makeController()
        windowService.windowList = [WindowInfo(
            windowID: 40915,
            ownerBundleID: "com.apple.finder",
            ownerName: "Finder",
            ownerPID: 20,
            title: "Debut",
            bounds: .zero,
            isOnScreen: true
        )]
        controller.excludedBundleIDs = ["com.apple.finder"]

        controller.recordWindowActivation(windowID: 40915)

        #expect(controller.spaceManager.allSpaces.flatMap(\.windows).isEmpty)
    }

    // Spaces are desktops, so when macOS reports a focused window on the desktop showing,
    // that outranks whatever Debut recorded earlier. The window moves to the showing space
    // rather than the user being moved to the window, and it must not end up in both.
    @Test("Cross-space window activation moves the window, not the user")
    func crossSpaceActivationMovesTheWindow() {
        let (controller, _, _) = makeController()
        let spaces = MockSpaceSwitcher(desktops: 2, current: 0)
        controller.spaceSwitcher = spaces
        let spaceAID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addFixtureDesktop()
        let spaceBID = controller.spaceManager.spaces[1].id

        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceAID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceBID)

        spaces.windowDesktops = [101: 1, 202: 1]
        controller.spaceManager.activateSpace(id: spaceAID)
        controller.switchToSpace(id: spaceBID)
        #expect(controller.spaceManager.activeSpaceID == spaceBID)

        controller.recordWindowActivation(windowID: 101)

        #expect(controller.spaceManager.activeSpaceID == spaceBID)
        #expect(!controller.spaceManager.spaces[0].windows.contains(where: { $0.windowID == 101 }))
        #expect(controller.spaceManager.spaces[1].windows.contains(where: { $0.windowID == 101 }))
    }

    @Test("Window cache reset can report diagnostics while rebuilding controller state")
    func windowCacheResetAvoidsExclusiveAccessCrash() {
        let windowService = MockWindowService()
        windowService.windowList = [
            WindowInfo(
                windowID: 202,
                ownerBundleID: "com.live",
                ownerName: "Live",
                ownerPID: 0,
                title: "Current",
                bounds: .zero,
                isOnScreen: true
            ),
        ]
        let discovery = WindowDiscoveryService(windowService: windowService)
        discovery.armingOverride = { _, _ in .armed }

        var manager = SpaceManager()
        manager.addWindow(
            SpaceWindow(
                windowID: 101,
                ownerBundleID: "com.ghost",
                ownerName: "Ghost",
                windowTitle: "Stale",
                ownerPID: 10
            ),
            toSpaceID: manager.activeSpaceID
        )
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: MockKeyboardService(),
            spaceManager: manager
        )

        controller.rebuildWindowCache(using: discovery)

        #expect(controller.spaceManager.activeSpace.windows.map(\.windowID) == [202])
        #expect(controller.selectedWindowIndex == 0)
    }

    // KHA-784: the reset collapsed three desktops into one stage, selected stage 1 whatever
    // macOS was showing, and the caller then activated an app as a side effect.
    @Test("Rebuilding the window cache keeps desktops, the one showing and focus")
    func windowCacheRebuildPreservesTopology() {
        let windowService = MockWindowService()
        windowService.apps = [AppInfo(bundleID: "com.live", name: "Live", pid: 20, isHidden: false)]
        windowService.windowList = [202, 303].map {
            WindowInfo(
                windowID: $0,
                ownerBundleID: "com.live",
                ownerName: "Live",
                ownerPID: 20,
                title: "W\($0)",
                bounds: CGRect(x: 0, y: 0, width: 800, height: 600),
                isOnScreen: true
            )
        }
        windowService.allWindowIDList = [202, 303]
        let spaces = MockSpaceSwitcher(desktops: 3, current: 2)
        spaces.windowDesktops = [202: 1, 303: 2]
        let discovery = WindowDiscoveryService(windowService: windowService)
        discovery.armingOverride = { _, _ in .armed }
        discovery.spaceSwitcher = spaces
        let controller = SpaceController(
            windowService: windowService,
            keyboardService: MockKeyboardService()
        )
        controller.spaceSwitcher = spaces
        controller.reconcileSpacesWithDesktops()
        let spaceIDs = controller.spaceManager.spaces.map(\.id)
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.ghost", ownerName: "Ghost", windowTitle: "Stale", ownerPID: 10),
            toSpaceID: spaceIDs[0]
        )

        controller.rebuildWindowCache(using: discovery)

        #expect(controller.spaceManager.spaces.map(\.id) == spaceIDs)
        #expect(controller.spaceManager.spaces.map { $0.windows.map(\.windowID) } == [[], [202], [303]])
        #expect(controller.spaceManager.activeSpaceID == spaceIDs[2])
        #expect(controller.selectedSpaceIndex == 2)
        #expect(windowService.activatedPID == nil)
        #expect(windowService.activatedBundleID == nil)
        #expect(windowService.raisedWindowIDs.isEmpty)
    }

    @Test("Cmd+Tab tap switches to second MRU window")
    func cmdTabTap() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)

        keyboardSvc.simulateEvent(.cmdTabTap)

        #expect(windowSvc.raisedWindowID == 202)
        #expect(controller.spaceManager.activeSpace.windows[0].windowID == 202)
    }

    @Test("Quick switch focuses the current app's MRU window in the target space")
    func quickSwitchKeepsCurrentApp() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let sourceSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.current", ownerName: "Current", windowTitle: "Source"),
            toSpaceID: sourceSpaceID
        )

        controller.spaceManager.addFixtureDesktop()
        let targetSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.other", ownerName: "Other", windowTitle: "Target MRU"),
            toSpaceID: targetSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.current", ownerName: "Current", windowTitle: "Target Current"),
            toSpaceID: targetSpaceID
        )
        controller.spaceManager.activateSpace(id: sourceSpaceID)

        keyboardSvc.simulateEvent(.switchToSpaceKeepingCurrentApplication(2))

        #expect(controller.spaceManager.activeSpaceID == targetSpaceID)
        #expect(windowSvc.raisedWindowID == 303)
        #expect(windowSvc.activatedBundleID == "com.current")
        #expect(controller.spaceManager.activeSpace.windows.first?.windowID == 303)
    }

    // Debut and macOS both write focus within a few milliseconds of the Space flip, so the
    // winner varies run to run, and `recordWindowActivation` then writes a lost race into the
    // space's MRU head — making a single loss permanent. Plain quick switch therefore moves the
    // desktop and leaves the choice of app to macOS.
    @Test("Quick switch moves the desktop without focusing anything")
    func quickSwitchDefaultsToTargetMRU() {
        let (controller, windowService, keyboardService) = makeController()
        let sourceSpaceID = controller.spaceManager.activeSpaceID
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.current", ownerName: "Current", windowTitle: "Source"),
            toSpaceID: sourceSpaceID
        )
        controller.spaceManager.addFixtureDesktop()
        let targetSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.other", ownerName: "Other", windowTitle: "Target MRU"),
            toSpaceID: targetSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.current", ownerName: "Current", windowTitle: "Same App"),
            toSpaceID: targetSpaceID
        )

        keyboardService.simulateEvent(.switchToSpace(2))

        #expect(controller.spaceManager.activeSpaceID == targetSpaceID)
        #expect(windowService.raisedWindowID == nil)
        #expect(windowService.activatedBundleID == nil)
    }

    @Test("Quick switch falls back to the target space's MRU window when the current app is absent")
    func quickSwitchFallsBackToTargetMRU() {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let sourceSpaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.current", ownerName: "Current", windowTitle: "Source"),
            toSpaceID: sourceSpaceID
        )

        controller.spaceManager.addFixtureDesktop()
        let targetSpaceID = controller.spaceManager.spaces[1].id
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 202, ownerBundleID: "com.other", ownerName: "Other", windowTitle: "Target MRU"),
            toSpaceID: targetSpaceID
        )
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 303, ownerBundleID: "com.third", ownerName: "Third", windowTitle: "Target Older"),
            toSpaceID: targetSpaceID
        )
        controller.spaceManager.activateSpace(id: sourceSpaceID)

        keyboardSvc.simulateEvent(.switchToSpaceKeepingCurrentApplication(2))

        #expect(controller.spaceManager.activeSpaceID == targetSpaceID)
        #expect(windowSvc.raisedWindowID == 202)
        #expect(windowSvc.activatedBundleID == "com.other")
    }

    @Test("Window previews persist for hidden windows")
    func previewPersistsWhenHidden() async {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)
        controller.spaceManager.addWindow(SpaceWindow(windowID: 202, ownerBundleID: "com.b", ownerName: "B", windowTitle: "T2"), toSpaceID: spaceID)

        // Create a test image with real pixel variation.
        let testImage = makeTestImage()

        // First overlay open — both windows capturable
        windowSvc.capturedImages = [101: testImage, 202: testImage]
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews[101] != nil })
        #expect(await waitUntil { controller.windowPreviews[202] != nil })
        keyboardSvc.simulateEvent(.escape)

        // Second overlay open — window 202 is hidden (capture returns nil)
        windowSvc.capturedImages = [101: testImage]  // 202 no longer capturable
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)

        // Window 202 should still have its previous preview
        #expect(controller.windowPreviews[101] != nil)
        #expect(controller.windowPreviews[202] != nil, "Hidden window should keep last captured preview")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("Stale window previews are cleaned up")
    func previewCleanup() async {
        let (controller, windowSvc, keyboardSvc) = makeController()
        let delegate = PreviewRefreshDelegate()
        controller.delegate = delegate
        let spaceID = controller.spaceManager.spaces[0].id
        controller.spaceManager.addWindow(SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "T1"), toSpaceID: spaceID)

        let testImage = makeTestImage()
        windowSvc.capturedImages = [101: testImage]

        // Open overlay to populate previews
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(await waitUntil { controller.windowPreviews[101] != nil })
        keyboardSvc.simulateEvent(.escape)

        // Remove window from space
        controller.spaceManager.removeWindow(windowID: 101, fromSpaceID: spaceID)

        // Open overlay again — stale preview should be cleaned up
        keyboardSvc.simulateEvent(.cmdTabHold)
        #expect(await delegate.overlayOpened.signalled(by: .now() + livenessTimeout) == .success)
        #expect(controller.windowPreviews[101] == nil, "Preview for removed window should be cleaned up")
        keyboardSvc.simulateEvent(.escape)
    }

    @Test("The focus probe timeout stays bounded")
    func focusProbeTimeoutIsBounded() {
        // Passing 0 to AXUIElementSetMessagingTimeout means "use the system
        // default", which is seconds long. That would put an unbounded
        // cross-process wait back on the overlay-open path.
        #expect(SpaceController.focusProbeTimeout > 0)
        #expect(SpaceController.focusProbeTimeout <= 0.1)
    }
}

/// Card shapes come from the sizes discovery reports, and stop coming while the overlay is up:
/// a window resized behind the overlay must not reflow the grid under the cursor.
@Suite("Window sizes behind the card shapes")
struct SpaceControllerWindowSizeTests {

    private func info(_ id: CGWindowID, _ size: CGSize) -> WindowInfo {
        WindowInfo(
            windowID: id,
            ownerBundleID: "com.a",
            ownerName: "A",
            ownerPID: 1,
            title: "W\(id)",
            bounds: CGRect(origin: .zero, size: size),
            isOnScreen: true
        )
    }

    private func makeController() -> (SpaceController, MockKeyboardService) {
        let keyboardService = MockKeyboardService()
        let controller = SpaceController(
            windowService: MockWindowService(),
            keyboardService: keyboardService,
            focusedWindowSnapshotProvider: { .unfocused }
        )
        return (controller, keyboardService)
    }

    @Test("Discovery records the size each window was found at")
    func recordsDiscoveredSizes() {
        let (controller, _) = makeController()

        controller.recordWindowSizes([
            info(101, CGSize(width: 1_600, height: 800)),
            info(102, CGSize(width: 600, height: 1_200)),
        ])

        #expect(controller.windowSizes[101] == CGSize(width: 1_600, height: 800))
        #expect(controller.windowSizes[102] == CGSize(width: 600, height: 1_200))
    }

    @Test("Sizes freeze for as long as the overlay is up")
    func sizesFreezeWhileOverlayIsVisible() {
        let (controller, keyboardService) = makeController()
        // Both windows are assigned, so a size that goes missing went missing to the freeze
        // rather than to the pruning that follows every window a space no longer holds.
        for id in [CGWindowID(101), CGWindowID(999)] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: id, ownerBundleID: "com.a", ownerName: "A", windowTitle: "W\(id)"),
                toSpaceID: controller.spaceManager.spaces[0].id
            )
        }
        controller.recordWindowSizes([info(101, CGSize(width: 1_600, height: 800))])

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(controller.isSpaceManagerVisible)
        controller.recordWindowSizes([
            info(101, CGSize(width: 400, height: 400)),
            info(999, CGSize(width: 500, height: 500)),
        ])

        #expect(controller.windowSizes[101] == CGSize(width: 1_600, height: 800))
        #expect(controller.windowSizes[999] == nil)
    }

    @Test("Sizes discovered while the overlay is up are taken once it closes")
    func sizesHeldDuringOverlayApplyAfterClose() {
        let (controller, keyboardService) = makeController()
        for id in [CGWindowID(101), CGWindowID(999)] {
            controller.spaceManager.addWindow(
                SpaceWindow(windowID: id, ownerBundleID: "com.a", ownerName: "A", windowTitle: "W\(id)"),
                toSpaceID: controller.spaceManager.spaces[0].id
            )
        }
        controller.recordWindowSizes([info(101, CGSize(width: 1_600, height: 800))])

        keyboardService.simulateEvent(.cmdTabHold)
        controller.recordWindowSizes([
            info(101, CGSize(width: 400, height: 400)),
            info(999, CGSize(width: 500, height: 1_000)),
        ])
        keyboardService.simulateEvent(.escape)

        #expect(!controller.isSpaceManagerVisible)
        #expect(controller.windowSizes[101] == CGSize(width: 400, height: 400))
        #expect(controller.windowSizes[999] == CGSize(width: 500, height: 1_000))
    }

    @Test("A window created as the overlay opens takes its own shape at the next overlay, not the display's")
    func windowCreatedDuringOverlayGetsItsShape() {
        let (controller, keyboardService) = makeController()
        keyboardService.simulateEvent(.cmdTabHold)
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 777, ownerBundleID: "com.a", ownerName: "A", windowTitle: "W777"),
            toSpaceID: controller.spaceManager.spaces[0].id
        )
        controller.recordWindowSizes([info(777, CGSize(width: 600, height: 1_200))])
        keyboardService.simulateEvent(.escape)

        keyboardService.simulateEvent(.cmdTabHold)

        #expect(controller.windowAspectsBySpace.flatMap { $0 }.contains(0.5))
    }

    @Test("Resizing a window reshapes its card without waiting for an app switch")
    func resizeUpdatesTheRecordedSize() {
        let (controller, _) = makeController()
        controller.recordWindowSizes([info(101, CGSize(width: 1_600, height: 800))])

        controller.recordWindowSize(windowID: 101, size: CGSize(width: 600, height: 1_200))

        #expect(controller.windowSizes[101] == CGSize(width: 600, height: 1_200))
    }

    @Test("A resize that lands while the overlay is up waits for it to close")
    func resizeFreezesWhileOverlayIsVisible() {
        let (controller, keyboardService) = makeController()
        controller.spaceManager.addWindow(
            SpaceWindow(windowID: 101, ownerBundleID: "com.a", ownerName: "A", windowTitle: "W101"),
            toSpaceID: controller.spaceManager.spaces[0].id
        )
        controller.recordWindowSizes([info(101, CGSize(width: 1_600, height: 800))])

        keyboardService.simulateEvent(.cmdTabHold)
        #expect(controller.isSpaceManagerVisible)
        controller.recordWindowSize(windowID: 101, size: CGSize(width: 400, height: 400))

        #expect(controller.windowSizes[101] == CGSize(width: 1_600, height: 800))
        keyboardService.simulateEvent(.escape)
        #expect(controller.windowSizes[101] == CGSize(width: 400, height: 400))
    }
}
