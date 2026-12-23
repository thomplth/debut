import AppKit
import CoreGraphics

/// Which switcher an overlay session is presenting.
public enum OverlayMode: Sendable, Equatable {
    /// Spaces drawn as a stack of stages, each holding the windows assigned to it.
    case stages
    /// Every live window across every space, flattened into one activation-ordered list.
    case altTab
}

final class PreviewCaptureMetrics: @unchecked Sendable {
    private let lock = NSLock()
    private let batchID: UUID
    private let firstID: UUID
    private var enumerationID: UUID?
    private var captureIDs: [CGWindowID: UUID] = [:]
    private var capturedCount = 0
    private var recordedFirst = false
    private let overlayPresentation: OverlayPresentationContext?
    private let overlayPresentationRecorder: OverlayPresentationRecorder
    private let performanceRecorder: PerformanceRecorder

    init(
        windowIDs: [CGWindowID],
        overlayPresentation: OverlayPresentationContext? = nil,
        overlayPresentationRecorder: OverlayPresentationRecorder = .shared,
        performanceRecorder: PerformanceRecorder = .shared
    ) {
        self.overlayPresentation = overlayPresentation
        self.overlayPresentationRecorder = overlayPresentationRecorder
        self.performanceRecorder = performanceRecorder
        batchID = performanceRecorder.begin(
            .previewAll,
            workload: .init(windows: windowIDs.count, captures: windowIDs.count),
            traceID: overlayPresentation?.traceID
        )
        firstID = performanceRecorder.begin(
            .previewFirst,
            workload: .init(windows: windowIDs.count, captures: min(1, windowIDs.count)),
            traceID: overlayPresentation?.traceID
        )
        enumerationID = performanceRecorder.begin(
            .previewEnumeration,
            workload: .init(windows: windowIDs.count),
            traceID: overlayPresentation?.traceID,
            sampleResources: false
        )
    }

    /// Per-window timers only start here. Beginning them in `init` charged every
    /// window for the shared enumeration wait that precedes any capture.
    func recordEnumeration(matchedWindowIDs: [CGWindowID]) {
        lock.withLock {
            endEnumerationLocked()
            for windowID in matchedWindowIDs where captureIDs[windowID] == nil {
                captureIDs[windowID] = performanceRecorder.begin(
                    .previewCapture,
                    workload: .init(captures: 1),
                    traceID: overlayPresentation?.traceID,
                    sampleResources: false
                )
            }
        }
    }

    func recordCapture(windowID: CGWindowID) {
        lock.withLock {
            if let captureID = captureIDs.removeValue(forKey: windowID) {
                _ = performanceRecorder.end(captureID)
            }
            capturedCount += 1
            if !recordedFirst {
                recordedFirst = true
                _ = performanceRecorder.end(firstID)
                if let overlayPresentation {
                    overlayPresentationRecorder.mark(
                        .firstPreviewCompleted,
                        for: overlayPresentation
                    )
                }
            }
        }
    }

    func finish() -> Int {
        lock.withLock {
            endEnumerationLocked()
            for captureID in captureIDs.values {
                _ = performanceRecorder.end(captureID)
            }
            captureIDs.removeAll()
            if !recordedFirst {
                recordedFirst = true
                _ = performanceRecorder.end(firstID)
                if let overlayPresentation {
                    overlayPresentationRecorder.mark(
                        .firstPreviewCompleted,
                        for: overlayPresentation
                    )
                }
            }
            _ = performanceRecorder.end(batchID)
            if let overlayPresentation {
                overlayPresentationRecorder.mark(.allPreviewsCompleted, for: overlayPresentation)
            }
            return capturedCount
        }
    }

    /// Must be called with `lock` held.
    private func endEnumerationLocked() {
        guard let enumerationID else { return }
        self.enumerationID = nil
        _ = performanceRecorder.end(enumerationID)
    }
}

/// A main-queue callback carried through a capture task and handed back to main.
struct MainQueueCompletion: @unchecked Sendable {
    let run: () -> Void
}

/// Counts across a capture batch's concurrent completions.
final class PreviewCaptureTally: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func increment() { lock.withLock { value += 1 } }
}

/// What a cached preview was captured from, so the next activation can tell whether it is
/// still trustworthy without re-capturing to find out.
private struct PreviewCacheEntry {
    let capturedAt: Date
    let windowTitle: String
    let captureBudget: PreviewCaptureBudget
    /// The window's size when it was captured, in points; `nil` when it had not been measured.
    let windowSize: CGSize?
    /// Which system appearance the window was drawn in: every window restyles on a light/dark
    /// switch, so a capture from before one is stale whatever its age (KHA-1085).
    let appearanceGeneration: Int

    /// Discovery and capture round sizes differently, so under a point is not a resize.
    func windowWasResized(to size: CGSize?) -> Bool {
        guard let windowSize, let size else { return false }
        return abs(windowSize.width - size.width) >= 1 || abs(windowSize.height - size.height) >= 1
    }
}

/// Completes a space commit only after every asynchronous window relocation has answered.
final class WindowRelocationBarrier: @unchecked Sendable {
    private let lock = NSLock()
    private var remaining: Int
    private var completion: (@Sendable () -> Void)?

    init(count: Int, completion: @escaping @Sendable () -> Void) {
        remaining = count
        self.completion = completion
    }

    func arrive() {
        let completion = lock.withLock { () -> (@Sendable () -> Void)? in
            remaining -= 1
            guard remaining == 0 else { return nil }
            defer { self.completion = nil }
            return self.completion
        }
        completion?()
    }
}

public protocol SpaceControllerDelegate: AnyObject {
    func spaceControllerDidOpenOverlay(_ controller: SpaceController)
    func spaceControllerDidOpenOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?
    )
    func spaceControllerDidCloseOverlay(_ controller: SpaceController)
    func spaceControllerDidCloseOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?
    )
    /// `fades` is true for a released selection, which the system switcher fades out briefly;
    /// every other close, Escape included, is immediate.
    func spaceControllerDidCloseOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?,
        fades: Bool
    )
    func spaceControllerDidUpdateSelection(_ controller: SpaceController)
    func spaceControllerDidSwitchSpace(_ controller: SpaceController)
    func spaceControllerDidMutateState(_ controller: SpaceController)
    /// A window the focus path admitted, which discovery's reconciliation never saw and so never
    /// armed. Without lifecycle notifications its destroy is unresolvable and the assignment
    /// outlives the window.
    func spaceController(
        _ controller: SpaceController,
        didAdmitWindow windowID: CGWindowID,
        ownerPID: pid_t
    )
    /// Whether a destroy notification already retired this window. Discovery honours its own
    /// tombstones on every snapshot it takes, but the focus path admits from a raw window list,
    /// so without asking here the verdict that evicted the window never reaches the one path
    /// that can let it back in. Also true while a creation probe holds the window back
    /// (KHA-789): the incident's transient Dia surface received focus this way.
    func spaceController(
        _ controller: SpaceController,
        isWindowRetired windowID: CGWindowID,
        ownerPID: pid_t
    ) -> Bool
}

public extension SpaceControllerDelegate {
    func spaceControllerDidOpenOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?
    ) {
        spaceControllerDidOpenOverlay(controller)
    }

    func spaceControllerDidCloseOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?
    ) {
        spaceControllerDidCloseOverlay(controller)
    }

    func spaceControllerDidCloseOverlay(
        _ controller: SpaceController,
        overlayPresentation: OverlayPresentationContext?,
        fades: Bool
    ) {
        spaceControllerDidCloseOverlay(controller, overlayPresentation: overlayPresentation)
    }

    func spaceController(
        _ controller: SpaceController,
        didAdmitWindow windowID: CGWindowID,
        ownerPID: pid_t
    ) {}

    func spaceController(
        _ controller: SpaceController,
        isWindowRetired windowID: CGWindowID,
        ownerPID: pid_t
    ) -> Bool { false }
}

public final class SpaceController: KeyboardEventDelegate, @unchecked Sendable {
    /// Deterministic override for focus-delivery tests. Production reads the process and visible
    /// window directly from `WindowService` after the event-tap callback has returned.
    public typealias FocusDeliveryProbe = @Sendable (
        pid_t,
        @escaping @Sendable (pid_t?, CGWindowID?) -> Void
    ) -> Void

    /// A pointer hover is a provisional overlay target. It uses stable identities because the
    /// preview can be rebuilt between the hover event and the command that consumes it.
    private struct OverlayTarget: Equatable {
        let spaceID: UUID
        let windowID: CGWindowID
    }

    /// Q and W only request a lifecycle change. Keep the request separate from both the
    /// assignment model and overlay presentation so a sheet can temporarily take over without
    /// pretending its document or process has disappeared.
    private struct PendingOverlayAction: Sendable {
        enum Kind: Equatable { case closeWindow, quitApplication }

        let id = UUID()
        let kind: Kind
        let sourceWindowID: CGWindowID
        let fallbackLocation: DesktopLocation?
    }

    private struct PendingSystemAttentionFocus {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let location: DesktopLocation
    }

    private struct PendingExternalDesktopActivation {
        let windowID: CGWindowID
        let location: DesktopLocation
        let sourceDesktopID: CGSSpaceID
        let observedAt: Date
    }

    public var spaceManager: SpaceManager {
        didSet { publishWindowOwnersIfChanged() }
    }
    /// The apps that own a live window, published from the model itself whenever they change.
    /// Most discovery paths mutate `spaceManager` in place without telling the delegate — an app
    /// quitting among them — and icon retention has to see every one (KHA-1105).
    public var onWindowOwnersChanged: ((Set<String>) -> Void)? {
        didSet {
            publishedWindowOwners = nil
            publishWindowOwnersIfChanged()
        }
    }
    private var publishedWindowOwners: Set<String>?
    public let windowService: any WindowService
    public let keyboardService: any KeyboardService
    public weak var delegate: SpaceControllerDelegate?
    public var onPracticeVerified: ((OnboardingPractice) -> Void)?
    public var onTutorialSelectionVerified: ((CGWindowID, OnboardingPractice) -> Void)?
    public var tutorialScope: TutorialSwitcherScope?
    public private(set) var activeTutorialScope: TutorialSwitcherScope?

    public var tutorialCoachmark: TutorialCoachmark? {
        guard let scope = activeTutorialScope else { return nil }
        let preview = overlaySpaceManager
        let selected = overlayMode == .altTab ? altTabSelection?.window.windowID
            : preview.spaces[safe: selectedSpaceIndex]?.windows[safe: selectedWindowIndex]?.windowID
        let targetDesktop = preview.spaces.firstIndex { $0.windowIDs.contains(scope.target.windowID) }
        return scope.coachmark(mode: overlayMode, selectedWindowID: selected, selectedDesktop: selectedSpaceIndex, targetDesktop: targetDesktop)
    }

    private var tutorialMovedWindowIDs: Set<CGWindowID> = []
    private var overlayPractice: OnboardingPractice?
    private var pendingPractice: (windowID: CGWindowID, practice: OnboardingPractice)?

    private var pendingSpaceFocus: (
        spaceID: UUID,
        windowID: CGWindowID,
        command: FocusCommand
    )?
    private var pendingSystemAttentionFocus: PendingSystemAttentionFocus?
    private var provisionalPointerTarget: OverlayTarget?
    /// Focus restored by macOS while Debut is traversing adjacent desktops is passive. Keep
    /// only the latest positively located candidate per display stack until the coordinator
    /// says the switch stopped; intermediate candidates then fail the showing-desktop check,
    /// while an early final candidate is applied once.
    private var deferredSwitchActivations: [String: CGWindowID] = [:]
    /// Native cross-desktop activation can report focus before the desktop-change notification.
    /// Keep that evidence separate from Debut-owned routes: it is consumed by the next confirmed
    /// desktop change only when the reported desktop is the one that actually arrived.
    private var pendingExternalDesktopActivations: [String: PendingExternalDesktopActivation] = [:]
    private var desktopSwitchIndicatorTracker = DesktopSwitchIndicatorTracker()
    private var stageStackTransaction = StageStackTransaction()
    /// The space each desktop staged in this session became, keyed by the id it was staged as.
    private var committedDesktopIDs: [UUID: UUID] = [:]
    /// Desktops a committed session removed while they were showing. Each goes once a desktop
    /// change shows that the commit's switch has left it.
    private var pendingShowingDesktopRemovals: Set<UUID> = []
    private var isStageStackCommitInFlight = false
    /// Oldest first. A refused close must not take an earlier request to the same app with it.
    private var pendingOverlayActions: [pid_t: [PendingOverlayAction]] = [:]

    public private(set) var isSpaceManagerVisible: Bool = false {
        didSet {
            if oldValue, !isSpaceManagerVisible { applyGeometryHeldDuringOverlay() }
        }
    }
    /// The input session continues after the visual overlay yields to confirmation UI. Its
    /// staged transaction is committed, without refocusing the selection, on modifier release.
    public private(set) var isOverlaySessionYielded: Bool = false
    public var selectedSpaceIndex: Int = 0
    public var selectedWindowIndex: Int = 0
    public private(set) var keyboardWindowMoveAnimation: KeyboardWindowMoveAnimation?
    private var keyboardWindowMoveSequence = 0
    /// Changes when a keyboard command reaches a visible overlay. Views use this generation to
    /// drop their pointer-only highlight and require fresh physical movement before hover can
    /// take selection ownership again.
    public private(set) var overlayKeyboardInteractionSequence = 0
    private var overlayViewUpdateSequence = 0

    /// Which switcher the one overlay session is presenting. The event tap tracks a single
    /// session, so the two can never be open at once.
    public private(set) var overlayMode: OverlayMode = .stages
    private var overlayFocusCommand: FocusCommand = .general

    /// The flat cross-space list the alt-tab switcher is cycling, snapshotted when it opens so
    /// the order cannot shift under the user mid-cycle as activations land.
    public private(set) var altTabEntries: [GlobalWindowEntry] = []
    public private(set) var altTabSelectionIndex: Int = 0

    public var altTabSelection: GlobalWindowEntry? {
        altTabEntries[safe: altTabSelectionIndex]
    }
    public private(set) var keyboardServiceStarted: Bool = false
    public var overlayPresentationDelay: TimeInterval
    public var previewRefreshPolicy: PreviewRefreshPolicy
    public var windowPreviewsEnabled = true {
        didSet {
            if !windowPreviewsEnabled {
                previewCaptureScheduler.reset()
                previewDebouncer.cancelAll()
                previewCaptureGeneration &+= 1
                windowPreviews.removeAll()
                previewCacheEntries.removeAll()
                variedWindowPreviewIDs.removeAll()
            }
        }
    }
    public var previewCacheTTL: TimeInterval
    /// The cards a preview is drawn in with the current size setting. A cached preview
    /// captured under another size is recaptured at the next activation.
    public var previewCaptureBudget = PreviewCaptureBudget(
        stageScale: CGFloat(AppSettings.defaultStageScale),
        displaySizes: []
    )

    /// The model rendered by the overlay, including interactions that are still waiting for
    /// the session commit. The persisted `spaceManager` remains the last committed state.
    public var overlaySpaceManager: SpaceManager {
        let preview = stageStackTransaction.preview(applyingTo: spaceManager)
        return activeTutorialScope?.filtering(preview) ?? preview
    }

    /// Window previews captured when overlay opens
    public private(set) var windowPreviews: [CGWindowID: CGImage] = [:] {
        didSet { previewStore.update(to: windowPreviews) }
    }
    /// The same previews, one observable slot per card, so a capture updates its card in place.
    public let previewStore = PreviewImageStore()
    public private(set) var variedWindowPreviewIDs: Set<CGWindowID> = []

    /// The size each window was last discovered at, which is the shape its card takes. Read from
    /// `WindowInfo.bounds` rather than from a preview: bounds arrive with discovery, while a
    /// capture arrives later and would resize a card the user is already looking at.
    public private(set) var windowSizes: [CGWindowID: CGSize] = [:]
    private var windowFrames: [CGWindowID: CGRect] = [:]

    private enum HeldWindowGeometry {
        case frame(CGRect)
        case resize(CGSize)
    }

    /// Geometry reported while the overlay is up, latest report per window, applied when it
    /// closes. Discovery reports a window's size only on a few events, so a report dropped here
    /// left a window created as the overlay opened on the display's shape until the next one.
    private var geometryHeldDuringOverlay: [CGWindowID: HeldWindowGeometry] = [:]

    private func applyGeometryHeldDuringOverlay() {
        let held = geometryHeldDuringOverlay
        geometryHeldDuringOverlay = [:]
        for (windowID, geometry) in held {
            switch geometry {
            case .frame(let frame):
                windowSizes[windowID] = frame.size
                windowFrames[windowID] = frame
            case .resize(let size):
                recordWindowSize(windowID: windowID, size: size)
            }
        }
    }

    /// Takes the sizes discovery just reported. A window resized behind the overlay must not
    /// reflow the grid under the cursor, so the shapes an overlay session opens with are the
    /// shapes it closes with, and anything reported meanwhile is taken once it closes.
    public func recordWindowSizes(_ windows: [WindowInfo]) {
        guard !isSpaceManagerVisible else {
            for window in windows {
                geometryHeldDuringOverlay[window.windowID] = .frame(window.bounds)
            }
            return
        }
        for window in windows {
            windowSizes[window.windowID] = window.bounds.size
            windowFrames[window.windowID] = window.bounds
        }
    }

    /// Takes the size one window was just resized to. Discovery reports sizes only when windows
    /// are found, an app is activated or the desktops change, and a resize is none of those, so
    /// without this a card kept its shape until the user switched apps.
    public func recordWindowSize(windowID: CGWindowID, size: CGSize) {
        guard !isSpaceManagerVisible else {
            if case .frame(var frame) = geometryHeldDuringOverlay[windowID] {
                frame.size = size
                geometryHeldDuringOverlay[windowID] = .frame(frame)
            } else {
                geometryHeldDuringOverlay[windowID] = .resize(size)
            }
            return
        }
        let previous = windowSizes[windowID]
        windowSizes[windowID] = size
        if var frame = windowFrames[windowID] {
            frame.size = size
            windowFrames[windowID] = frame
        }
        // A report under a point off is rounding, not a resize the preview would show.
        if let previous, abs(previous.width - size.width) >= 1 || abs(previous.height - size.height) >= 1 {
            capturePreviewInBackground(windowID, reason: "resized", settled: false)
        }
        // Transient, so a drag that reports every frame refreshes the observable state block
        // without any of it reaching durable storage.
        diag.report("window_resized", level: .transient, details: [
            "windowID": "\(windowID)",
            "size": "\(Int(size.width))x\(Int(size.height))",
        ])
    }

    /// The shape of every window the overlay is showing, by space. Cards no longer all have the
    /// same width, so a count alone no longer locates one for a caller outside the process. The
    /// stage-scale setting is already applied by such callers, and so is this one.
    public var windowAspectsBySpace: [[CGFloat?]] {
        let visibleSpaceManager = isSpaceManagerVisible ? overlaySpaceManager : spaceManager
        return visibleSpaceManager.spaces.map { space in
            space.windows.map { StageWindowData.contentAspect(of: windowSizes[$0.windowID]) }
        }
    }

    /// Spaces separated by `;`, windows within one by `,`, an unmeasured window by `?`. A
    /// diagnostic value is a string, and an empty space has to survive the round trip as an
    /// empty space rather than disappearing from the list.
    ///
    /// Written exactly, not rounded: E2E lays these out with the overlay's own code to aim the
    /// pointer, and a window as wide as the display rounded to four places came back a hair
    /// narrower than its neighbours, which was enough to rebalance the rows (KHA-854).
    static func encode(_ aspects: [[CGFloat?]]) -> String {
        aspects
            .map { $0.map { $0.map { "\(Double($0))" } ?? "?" }.joined(separator: ",") }
            .joined(separator: ";")
    }

    public static func decodeWindowAspects(_ encoded: String) -> [[CGFloat?]] {
        encoded.split(separator: ";", omittingEmptySubsequences: false).map { space in
            space.isEmpty ? [] : space.split(separator: ",", omittingEmptySubsequences: false).map {
                Double($0).map { CGFloat($0) }
            }
        }
    }

    /// The windows the overlay is showing, by space, in MRU order, named the way Debut names
    /// them internally. Where window titles are withheld a card falls back to its owner's
    /// name, so every card of one app reads alike and text cannot tell them apart; a window
    /// ID is answerable from outside the process whatever permissions the reader holds.
    public var windowIDsBySpace: [[CGWindowID]] {
        let visibleSpaceManager = isSpaceManagerVisible ? overlaySpaceManager : spaceManager
        return visibleSpaceManager.spaces.map { $0.windows.map(\.windowID) }
    }

    static func encode(_ windowIDs: [[CGWindowID]]) -> String {
        windowIDs
            .map { $0.map(String.init).joined(separator: ",") }
            .joined(separator: ";")
    }

    public static func decodeWindowIDs(_ encoded: String) -> [[CGWindowID]] {
        encoded.split(separator: ";", omittingEmptySubsequences: false).map { space in
            space.split(separator: ",").compactMap { CGWindowID($0) }
        }
    }

    /// The macOS desktops that back the spaces. The space at index N is desktop N.
    public var spaceSwitcher: (any SpaceSwitching)?

    /// Off leaves cross-desktop window activation to macOS, preserving the system transition.
    public var fasterDesktopSwitchingEnabled = true

    /// Where the frontmost app's focused window sat when the overlay last opened, in Quartz
    /// global coordinates. The delegate resolves it to the display it presents the stages on.
    public private(set) var focusedWindowFrame: CGRect?

    /// The focused window sampled by the same bounded probe. Option-Tab uses it to repair MRU
    /// before it assumes entry zero is the window the user is leaving.
    public private(set) var focusedWindowID: CGWindowID?

    /// Whether that window owned a fullscreen Space. The stages are presented either way; this
    /// is what tells a diagnostic reader which of the two presentations it is looking at.
    public private(set) var focusedWindowIsFullscreen: Bool = false

    private var preOverlaySpaceID: UUID?
    private var preOverlaySpaceStackID: String?
    private var previousSpaceID: UUID?
    private var overlayPresentationGeneration: UInt = 0
    private var isOverlayPresented: Bool = false
    private let focusedWindowSnapshotProvider: (() -> FocusedWindowSnapshot)?
    /// Debut's own key window, read locally. Focus reports never name this process's windows,
    /// so this is the only way the probe learns the user is on Settings or a tutorial window.
    private let ownKeyWindowProvider: (() -> FocusedWindowSnapshot?)?
    private lazy var previewCaptureScheduler = PreviewCaptureScheduler { [weak self] batch, completion in
        self?.runPreviewCaptureBatch(batch, completion: completion)
    }
    /// Set while the screen is locked, the displays sleep or another session is in front:
    /// background captures are dropped, since they would cost the same and show nothing.
    public var previewCaptureSuspended = false {
        didSet {
            guard previewCaptureSuspended != oldValue else { return }
            if previewCaptureSuspended {
                previewCaptureScheduler.dropBackground()
                previewDebouncer.cancelAll()
            }
            previewFreshness.captureSuspensionChanged(previewCaptureSuspended)
            diag.report("preview_capture_availability", details: [
                "suspended": "\(previewCaptureSuspended)",
            ])
        }
    }
    private var appearanceGeneration = 0

    /// How long a window must stop changing before its debounced background capture fires.
    public var backgroundPreviewSettleDelay: TimeInterval = PreviewCaptureDebouncer.defaultSettleDelay
    /// A title change captures a window at most once in this long, counted from its last
    /// capture for any reason (KHA-1111). Below the preview TTL, so the trailing change still
    /// lands before age alone would ask for it.
    public var titlePreviewCaptureInterval: TimeInterval = SpaceController.defaultTitlePreviewCaptureInterval
    public static let defaultTitlePreviewCaptureInterval: TimeInterval = 30
    private lazy var previewDebouncer = PreviewCaptureDebouncer(
        delay: { [weak self] in self?.backgroundPreviewSettleDelay ?? PreviewCaptureDebouncer.defaultSettleDelay },
        fire: { [weak self] windowID, reason in
            guard let self, self.isOnShowingDesktop(windowID) else { return }
            self.captureWindowPreviews(windowIDs: [windowID], reason: reason, priority: .background)
        }
    )
    /// The overlay open whose captures are queued, so the batch that carries them is timed
    /// against its trace.
    private var pendingCaptureOverlayPresentation: OverlayPresentationContext?
    private var previewCaptureGeneration: UInt = 0
    private var previewCacheEntries: [CGWindowID: PreviewCacheEntry] = [:]
    private var pendingPreviewCaptureIDs: [CGWindowID] = []
    let clock: @Sendable () -> Date
    private let pointerButtonIsHeld: @Sendable () -> Bool
    let previewFreshness: PreviewFreshnessRecorder

    /// Activation carries a bare window ID, so the controller has to answer the exclusion
    /// question itself rather than relying on discovery's already-filtered snapshots.
    public var excludedBundleIDs: Set<String> = []
    private var frontmostAppIsExcluded = false
    private var frontmostAppBundleID: String?
    /// The window Debut last asked the window server to front, pending the focus report it causes.
    private var focusRequest: (windowID: CGWindowID, ownerPID: pid_t, at: Date)? {
        didSet {
            guard let focusRequest else { return }
            onFocusRequested?(focusRequest.windowID, focusRequest.ownerPID)
        }
    }
    /// Tells window-server focus tracking which window an activation Debut causes will name.
    public var onFocusRequested: ((CGWindowID, pid_t) -> Void)?
    private var pendingFront: (windowID: CGWindowID, ownerPID: pid_t)?
    var lastIssuedSwitch: IssuedSpaceSwitch?
    private var withheldFront: (windowID: CGWindowID, ownerPID: pid_t, spaceID: UUID)?
    private struct FollowingWindowMove {
        let id = UUID()
        let windowID: CGWindowID
        let ownerPID: pid_t
        let stackID: String
        var destinationID: UUID
        var relocating = false
        /// Set only for an ignored app's window, which no stage holds: the space whose desktop
        /// the window server last confirmed it on. Such a move is followed by the
        /// system-attention route, which focuses a window without admitting it.
        var ignoredSourceID: UUID?
    }
    private var followingWindowMove: FollowingWindowMove?

    /// Runtime desktop snapshots must defer to this controller's in-flight move until its
    /// route completes; WindowServer can briefly report the desktop just left during a swipe.
    var controllerOwnedMoveWindowIDs: Set<CGWindowID> {
        applicationRelocationWindowIDs.union(followingWindowMove.map { [$0.windowID] } ?? [])
    }
    var applicationRelocationWindowIDs: Set<CGWindowID> = []
    var applicationRevealCompanions: (windowIDs: Set<CGWindowID>, at: Date)?
    public var applicationShortcuts: [ApplicationShortcut] = []
    public var applications: any ApplicationControlling = WorkspaceApplicationControl()

    private enum FocusCommand: String {
        case commandTab = "command_tab"
        case moveFocusedWindow = "move_focused_window"
        case general
    }
    private struct PendingFocusDelivery {
        let windowID: CGWindowID
        let ownerPID: pid_t
        let spaceID: UUID
        let sourceWindowID: CGWindowID?
        let command: FocusCommand
        let requiresVisibleWindow: Bool
        var attempt: Int
        var revision: UInt
    }
    private var pendingFocusDelivery: PendingFocusDelivery?
    private let focusDeliveryRaise = FocusDeliveryRaise()
    private var focusDeliveryRevision: UInt = 0
    private let focusDeliveryProbe: FocusDeliveryProbe?
    private let focusDeliveryVerificationDelay: TimeInterval
    private let windowMoveSettleDelay: TimeInterval
    let diag: DiagnosticReporter
    private let overlayPresentationRecorder: OverlayPresentationRecorder
    private var activeOverlayPresentation: OverlayPresentationContext?

    public init(
        windowService: any WindowService,
        keyboardService: any KeyboardService,
        spaceManager: SpaceManager = SpaceManager(),
        overlayPresentationDelay: TimeInterval = AppSettings.defaultOverlayPresentationDelay,
        focusedWindowSnapshotProvider: (() -> FocusedWindowSnapshot)? = nil,
        ownKeyWindowProvider: (() -> FocusedWindowSnapshot?)? = nil,
        focusDeliveryProbe: FocusDeliveryProbe? = nil,
        focusDeliveryVerificationDelay: TimeInterval = 0.12,
        windowMoveSettleDelay: TimeInterval = SpaceController.defaultWindowMoveSettleDelay,
        overlayPresentationRecorder: OverlayPresentationRecorder = .shared,
        previewRefreshPolicy: PreviewRefreshPolicy = .lastActiveOnly,
        previewCacheTTL: TimeInterval = AppSettings.defaultPreviewCacheTTL,
        clock: @escaping @Sendable () -> Date = Date.init,
        pointerButtonIsHeld: @escaping @Sendable () -> Bool = { false },
        diagnosticReporter: DiagnosticReporter = .shared,
        previewFreshness: PreviewFreshnessRecorder? = nil
    ) {
        self.windowService = windowService
        self.keyboardService = keyboardService
        self.spaceManager = spaceManager
        self.overlayPresentationDelay = overlayPresentationDelay
        self.focusedWindowSnapshotProvider = focusedWindowSnapshotProvider
        // An injected probe stands in for every live focus read, AppKit's key window included.
        self.ownKeyWindowProvider = ownKeyWindowProvider
            ?? focusedWindowSnapshotProvider.map { _ in { nil } }
        self.focusDeliveryProbe = focusDeliveryProbe
        self.focusDeliveryVerificationDelay = focusDeliveryVerificationDelay
        self.windowMoveSettleDelay = windowMoveSettleDelay
        self.overlayPresentationRecorder = overlayPresentationRecorder
        self.previewRefreshPolicy = previewRefreshPolicy
        self.previewCacheTTL = previewCacheTTL
        self.clock = clock
        self.pointerButtonIsHeld = pointerButtonIsHeld
        self.diag = diagnosticReporter
        self.previewFreshness = previewFreshness ?? PreviewFreshnessRecorder(
            report: { [diagnosticReporter] event, level, details in
                diagnosticReporter.report(event, level: level, details: details)
            }
        )

        let started = keyboardService.start(delegate: self)
        self.keyboardServiceStarted = started
        diag.report(started ? "event_tap_created" : "event_tap_failed")

        diag.setMainQueueStateProvider { [weak self] in
            self?.diagnosticState ?? ["error": "controller deallocated"]
        }
    }

    /// The state block E2E reads out of `diagnostic.json`.
    ///
    /// `activeSpaceIndex` is the desktop showing and `selectedSpaceIndex` is the overlay's
    /// cursor. They are only the same while the overlay drives the switch — a desktop the
    /// user changes themselves moves one and not the other.
    public var diagnosticState: [String: String] {
        let visibleSpaceManager = isSpaceManagerVisible ? overlaySpaceManager : spaceManager
        let activeSpaceIndex = visibleSpaceManager.spaces
            .firstIndex(where: { $0.id == visibleSpaceManager.activeSpaceID }) ?? 0
        return [
            "overlayVisible": "\(isSpaceManagerVisible)",
            "focusedWindowFullscreen": "\(focusedWindowIsFullscreen)",
            "spaceCount": "\(visibleSpaceManager.spaces.count)",
            "spaceStackCount": "\(visibleSpaceManager.connectedSpaceStacks.count)",
            "selectedSpaceStackID": visibleSpaceManager.selectedSpaceStackID,
            "selectedDisplayName": visibleSpaceManager.selectedSpaceStack?.displayName ?? "unknown",
            "spaceCountsByStack": visibleSpaceManager.connectedSpaceStacks
                .map { "\($0.displayName):\($0.spaces.count)" }
                .joined(separator: ","),
            "activeSpaceIndex": "\(activeSpaceIndex)",
            "selectedSpaceIndex": "\(selectedSpaceIndex)",
            "selectedWindowIndex": "\(selectedWindowIndex)",
            "eventTapRunning": "\(keyboardService.isRunning)",
            "eventTapStarted": "\(keyboardServiceStarted)",
            "pendingOverlayActionCount": "\(pendingOverlayActions.count)",
            "overlaySessionYielded": "\(isOverlaySessionYielded)",
            "windowsInActiveSpace": "\(visibleSpaceManager.activeSpace.windows.count)",
            "maxWindowsInSpace": "\(visibleSpaceManager.spaces.map(\.windows.count).max() ?? 0)",
            "windowCountsBySpace": visibleSpaceManager.spaces
                .map { String($0.windows.count) }
                .joined(separator: ","),
            "windowAspectsBySpace": Self.encode(windowAspectsBySpace),
            "overlayCardStyle": OverlayCardStyle(previewsAvailable: windowPreviewsEnabled).rawValue,
            "windowIDsBySpace": Self.encode(windowIDsBySpace),
            "tutorialOverlay": String(isSpaceManagerVisible && activeTutorialScope != nil),
            "tutorialCoachAction": tutorialCoachmark?.action ?? "",
            "windowPreviewCount": "\(windowPreviews.count)",
            "variedWindowPreviewCount": "\(variedWindowPreviewIDs.count)",
            "appIconCount": "\(AppIconCache.shared.cachedCounts.icons)",
            "appIconAppCount": "\(AppIconCache.shared.cachedCounts.apps)",
        ]
    }

    private func publishWindowOwnersIfChanged() {
        guard let onWindowOwnersChanged else { return }
        let owners = spaceManager.liveWindowOwnerBundleIDs
        guard owners != publishedWindowOwners else { return }
        publishedWindowOwners = owners
        onWindowOwnersChanged(owners)
    }

    // MARK: - Space switching

    /// Makes the space list match the desktops macOS actually has.
    ///
    /// Spaces are desktops, so the space list only ever changes here: a desktop added or
    /// removed through `addDesktop`/`removeDesktop` reaches the model by the same route as one
    /// added in Mission Control. A space with no desktop behind it is a switch target that
    /// silently does nothing, and a desktop with no space is invisible to the switcher.
    /// Called on launch and whenever the desktop set may have changed.
    public func reconcileSpacesWithDesktops() {
        guard let spaceSwitcher else {
            diag.report("spaces_reconcile_refused", details: ["reason": "noSpaceSwitcher"])
            return
        }
        let topology = spaceSwitcher.spaceTopology()
        if !topology.stacks.isEmpty {
            desktopSwitchIndicatorTracker.seed(with: topology)
        }
        reconcileSpaces(with: topology)
        fileAllDesktopsWindowsOnShowingDesktops(in: topology)
    }

    // MARK: - Desktop management

    /// Whether desktops can be added and removed from Debut. Only macOS 27 adopts a desktop
    /// created this way; elsewhere the commands stay inert (KHA-1087).
    public var canManageDesktops: Bool { spaceSwitcher?.canManageDesktops ?? false }

    /// Adds a desktop after the last one on the selected display, without Mission Control.
    ///
    /// The model gains its space by reconciling, never directly, so a desktop macOS did not
    /// list is never a stage. Completes on the main queue with the new space's id, or nil.
    public func addDesktop(completion: (@Sendable (UUID?) -> Void)? = nil) {
        addDesktop(onStack: spaceManager.selectedSpaceStack?.id, placement: .end, completion: completion)
    }

    private func addDesktop(onStack stackID: String?, placement: DesktopPlacement,
                            completion: (@Sendable (UUID?) -> Void)? = nil) {
        guard let switcher = spaceSwitcher, switcher.canManageDesktops, let stackID
        else {
            diag.report("desktop_add_refused", details: ["reason": "unsupported"])
            completion?(nil)
            return
        }
        switcher.createDesktop(onStack: stackID, placement: placement) { [weak self] location in
            let controller = self
            let finish: @Sendable () -> Void = {
                guard let controller, let location else {
                    completion?(nil)
                    return
                }
                controller.reconcileSpacesWithDesktops()
                let spaceID = controller.spaceManager.spaceID(stackID: location.stackID, at: location.index)
                controller.diag.report("desktop_added", details: [
                    "stackID": location.stackID,
                    "desktopID": "\(location.desktopID)",
                    "space": spaceID.map { controller.spaceLabel(forID: $0) } ?? "none",
                ])
                completion?(spaceID)
            }
            if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
        }
    }

    /// Removes the desktop behind a space that is not showing. Its windows join the showing
    /// space, which is where macOS puts them. Completes on the main queue.
    public func removeDesktop(spaceID: UUID, completion: (@Sendable (Bool) -> Void)? = nil) {
        guard let switcher = spaceSwitcher, switcher.canManageDesktops,
              let stackID = spaceManager.spaceStackID(containingSpaceID: spaceID),
              let stack = spaceManager.spaceStacks.first(where: { $0.id == stackID }),
              let index = stack.spaces.firstIndex(where: { $0.id == spaceID }),
              let location = switcher.spaceTopology().stack(id: stackID)?.location(at: index)
        else {
            diag.report("desktop_remove_refused", details: [
                "space": spaceLabel(forID: spaceID), "reason": "unsupported",
            ])
            completion?(false)
            return
        }
        switcher.removeDesktop(location) { [weak self] removed in
            let controller = self
            let finish: @Sendable () -> Void = {
                guard let controller, removed else {
                    completion?(false)
                    return
                }
                let showingID = controller.spaceManager.spaceStacks
                    .first(where: { $0.id == stackID })?.activeSpaceID
                let label = controller.spaceLabel(forID: spaceID)
                if let showingID {
                    controller.spaceManager.mergeSpace(id: spaceID, intoSpaceID: showingID)
                }
                controller.reconcileSpacesWithDesktops()
                controller.diag.report("desktop_removed", details: [
                    "stackID": stackID,
                    "desktopID": "\(location.desktopID)",
                    "space": label,
                ])
                controller.delegate?.spaceControllerDidMutateState(controller)
                completion?(true)
            }
            if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
        }
    }

    /// Re-reads the topology and files every window assigned to all desktops under the desktop
    /// showing. For assignments made without a desktop event, such as a relaunched app's
    /// windows restored to the spaces they were saved in.
    public func fileAllDesktopsWindowsOnShowingDesktops() {
        guard let topology = spaceSwitcher?.spaceTopology() else { return }
        fileAllDesktopsWindowsOnShowingDesktops(in: topology)
    }

    /// A window assigned to All Desktops is on whichever desktop the user is looking at, so the
    /// showing space of its stack claims it. Its activation stamp travels with it, which keeps
    /// its one place in the global MRU order: Ctrl+number or a swipe leaves it exactly as far
    /// forward as it was, and macOS agrees by keeping it focused across the switch (KHA-853).
    private func fileAllDesktopsWindowsOnShowingDesktops(in topology: SpaceTopology) {
        guard let switcher = spaceSwitcher else { return }
        let showingSpaceIDs = Set(topology.stacks.compactMap { stack in
            stack.currentDesktopIndex.flatMap { spaceManager.spaceID(stackID: stack.id, at: $0) }
        })
        let candidates = spaceManager.allSpaces
            .filter { !showingSpaceIDs.contains($0.id) }
            .flatMap(\.windows).map(\.windowID)
        let locations = switcher.allDesktopsWindowLocations(among: candidates, in: topology)
        var moved = false
        for (windowID, location) in locations.sorted(by: { $0.key < $1.key }) {
            guard let sourceID = spaceManager.spaceContainingWindow(windowID: windowID),
                  let targetID = spaceManager.spaceID(stackID: location.stackID, at: location.index),
                  sourceID != targetID,
                  let window = spaceManager.allSpaces.lazy.flatMap(\.windows)
                      .first(where: { $0.windowID == windowID })
            else { continue }
            spaceManager.refileWindowByActivation(windowID: windowID, toSpaceID: targetID)
            diag.report("window_reassigned", details: [
                "windowID": "\(windowID)",
                "bundleID": window.ownerBundleID,
                "windowTitle": window.windowTitle,
                "fromSpace": spaceLabel(forID: sourceID),
                "toSpace": spaceLabel(forID: targetID),
                "reason": "all_desktops",
            ])
            moved = true
        }
        if moved { delegate?.spaceControllerDidMutateState(self) }
    }

    /// Presentation consumes the topology already refreshed by launch, desktop-change, and
    /// display-change events. A live WindowServer read here would make the global shortcut wait
    /// behind whichever compositor work caused the user to need it.
    private func reconcileSpacesWithCachedDesktops() {
        guard let topology = spaceSwitcher?.cachedSpaceTopology() else { return }
        if !topology.stacks.isEmpty {
            desktopSwitchIndicatorTracker.seed(with: topology)
        }
        reconcileSpaces(with: topology)
    }

    private func reconcileSpaces(with topology: SpaceTopology) {
        guard topology.hasDesktops else {
            diag.report("spaces_reconcile_refused", details: ["reason": "noDesktopsReported"])
            return
        }
        // Compared whole rather than by count: reordering desktops in Mission Control leaves
        // both counts identical, so a count check calls a reorder a no-op and nothing persists
        // or redraws the new order.
        let stacksBefore = spaceManager.spaceStacks
        let stackCountBefore = spaceManager.connectedSpaceStacks.count
        let spaceCountBefore = spaceManager.allSpaces.count
        spaceManager.reconcileSpaceStacks(with: topology)
        let stackCountAfter = spaceManager.connectedSpaceStacks.count
        let spaceCountAfter = spaceManager.allSpaces.count
        if stacksBefore != spaceManager.spaceStacks {
            diag.report("spaces_reconciled", details: [
                "separateSpaces": "\(topology.separateSpaces)",
                "stackCountBefore": "\(stackCountBefore)",
                "stackCountAfter": "\(stackCountAfter)",
                "spacesBefore": "\(spaceCountBefore)",
                "spacesAfter": "\(spaceCountAfter)",
            ])
            delegate?.spaceControllerDidMutateState(self)
        }
    }

    /// Call whenever macOS reports the active Space changed.
    ///
    /// The desktop set is rechecked first, not only the active index. Mission Control can add
    /// or remove a desktop at any moment, and reconciling solely at launch left the space list
    /// wrong for the rest of the session — windows on a desktop past the end of the space array
    /// have nowhere to go. The notification fires once the Space change has settled, so this is
    /// the earliest honest point to re-ask.
    @discardableResult
    public func desktopDidChange() -> [DesktopSwitchIndicatorPresentation] {
        lastDesktopArrival = clock()
        // Let the switcher confirm the completed hop before reconciling the model. A far
        // target may start its next adjacent hop here, which also tells deferred focus that
        // an intermediate desktop is expected rather than a user overtaking the switch.
        spaceSwitcher?.spaceDidChange()
        let topology = spaceSwitcher?.spaceTopology()
        let confirmedChanges: [DesktopSwitchIndicatorPresentation] = if let topology,
            !topology.stacks.isEmpty {
            desktopSwitchIndicatorTracker.recordConfirmedChanges(in: topology)
        } else {
            []
        }
        // Keep the tracker's confirmed baseline current, but do not visually announce a
        // desktop that is only an intermediate stop on a Debut-owned route. Unexpected
        // landings clear the route above and remain visible; the final endpoint does too.
        // A window move chain posts each hop separately, so its stops are filtered by route.
        let indicatorPresentations = confirmedChanges.filter { presentation in
            !(spaceSwitcher?.isSwitchInFlight(stackID: presentation.stackID) ?? false)
                && !isIntermediateWindowMoveStop(presentation)
        }
        let previousActiveSpaceID = spaceManager.activeSpaceID
        if let topology {
            reconcileSpaces(with: topology)
            fileAllDesktopsWindowsOnShowingDesktops(in: topology)
        } else {
            reconcileSpacesWithDesktops()
        }
        if spaceManager.activeSpaceID != previousActiveSpaceID {
            reportRevertIfPulledOffDestination(leftSpaceID: previousActiveSpaceID,
                                               landedSpaceID: spaceManager.activeSpaceID)
            previousSpaceID = previousActiveSpaceID
            diag.report("active_space_synced", details: [
                "to": spaceLabel(forID: spaceManager.activeSpaceID),
                "reason": "desktop_changed_externally",
            ])
            delegate?.spaceControllerDidMutateState(self)
            delegate?.spaceControllerDidSwitchSpace(self)
        }
        applyPendingExternalDesktopActivations(in: topology)
        applyDeferredSwitchActivations()
        captureShowingDesktopsInBackground()
        applyPendingSpaceFocus()
        continueFollowingWindowMove()
        removeDepartedShowingDesktops()
        return indicatorPresentations
    }

    /// Resolves focus events held while a Debut-initiated switch was in flight.
    ///
    /// This runs after `spaceDidChange()` advances or completes the route. An intermediate hop
    /// still has another gesture in flight and remains deferred. At the final or unexpected
    /// landing, `recordWindowActivation` validates the candidate against the desktop now
    /// showing before it is allowed to touch MRU. Explicit pending focus runs afterwards and
    /// therefore wins over macOS's passive final focus.
    ///
    /// A candidate the explicit focus is about to overrule is dropped rather than recorded.
    /// Applying both left the flashed window stamped just under the target, so a window the
    /// user only saw during the transition outranked the space they came from in the global
    /// Option-Tab order.
    private func applyDeferredSwitchActivations() {
        guard let switcher = spaceSwitcher else {
            deferredSwitchActivations.removeAll()
            return
        }
        for stackID in Array(deferredSwitchActivations.keys)
        where !switcher.isSwitchInFlight(stackID: stackID) {
            guard let windowID = deferredSwitchActivations.removeValue(forKey: stackID) else {
                continue
            }
            if let desktopLocation = switcher.desktopLocation(forWindow: windowID),
               let showingDesktopID = switcher.spaceTopology()
                   .stack(id: desktopLocation.stackID)?.currentDesktopID,
               showingDesktopID != desktopLocation.desktopID {
                diag.report("window_activation_ignored", level: .transient, details: [
                    "reason": "transient_desktop_departed",
                    "stackID": desktopLocation.stackID,
                    "windowID": "\(windowID)",
                ])
                continue
            }
            if pendingFocusSupersedes(windowID: windowID, onStack: stackID) {
                diag.report("window_activation_ignored", level: .transient, details: [
                    "reason": "explicit_focus_pending",
                    "stackID": stackID,
                    "windowID": "\(windowID)",
                ])
                continue
            }
            recordWindowActivation(windowID: windowID)
        }
    }

    /// Resolves focus that arrived just before a native desktop switch completed. A callback for
    /// a desktop that is not showing is normally stale, but same-app cross-desktop launches do
    /// not emit a new application activation and can deliver this ordering legitimately. The
    /// next desktop notification decides: only a fresh candidate on the desktop that arrived is
    /// credited, and every other candidate is discarded rather than surviving to a later visit.
    private func applyPendingExternalDesktopActivations(in topology: SpaceTopology?) {
        guard !pendingExternalDesktopActivations.isEmpty else { return }
        guard let switcher = spaceSwitcher else {
            pendingExternalDesktopActivations.removeAll()
            return
        }
        let topology = topology ?? switcher.spaceTopology()
        for stackID in Array(pendingExternalDesktopActivations.keys) {
            guard let pending = pendingExternalDesktopActivations.removeValue(forKey: stackID)
            else { continue }
            guard clock().timeIntervalSince(pending.observedAt) < Self.focusRequestFailsafe else {
                diag.report("window_activation_ignored", level: .transient, details: [
                    "reason": "desktop_change_candidate_expired",
                    "stackID": stackID,
                    "windowID": "\(pending.windowID)",
                ])
                continue
            }
            guard let currentDesktopID = topology.stack(id: stackID)?.currentDesktopID else {
                continue
            }
            if currentDesktopID == pending.sourceDesktopID {
                pendingExternalDesktopActivations[stackID] = pending
                continue
            }
            guard currentDesktopID == pending.location.desktopID,
                  switcher.desktopLocation(forWindow: pending.windowID) == pending.location
            else {
                diag.report("window_activation_ignored", level: .transient, details: [
                    "reason": "desktop_change_landed_elsewhere",
                    "stackID": stackID,
                    "windowID": "\(pending.windowID)",
                ])
                continue
            }
            if pendingFocusSupersedes(windowID: pending.windowID, onStack: stackID) {
                diag.report("window_activation_ignored", level: .transient, details: [
                    "reason": "explicit_focus_pending",
                    "stackID": stackID,
                    "windowID": "\(pending.windowID)",
                ])
                continue
            }
            recordWindowActivation(windowID: pending.windowID)
        }
    }

    /// True when `applyPendingSpaceFocus` is about to focus a different window on this stack.
    /// A pending focus whose desktop is not showing is still travelling or already lost, so it
    /// cannot overrule anything and the held candidate stands on its own evidence.
    private func pendingFocusSupersedes(windowID: CGWindowID, onStack stackID: String) -> Bool {
        guard let pending = pendingSpaceFocus, pending.windowID != windowID,
              spaceManager.spaceStackID(containingSpaceID: pending.spaceID) == stackID,
              let index = spaceManager.spaceIndex(id: pending.spaceID)
        else { return false }
        return spaceSwitcher?.spaceTopology().stack(id: stackID)?.currentDesktopIndex == index
    }

    /// Focuses the window a space switch asked for, now that its desktop is showing.
    ///
    /// A switch that focused its target straight away was focusing it on the desktop it was
    /// leaving, because the Dock consumes the forged swipe asynchronously. macOS then
    /// restored its own idea of focus as the Space settled and overwrote the choice.
    private func applyPendingSpaceFocus() {
        // A later press may already be moving this window past the desktop just reached.
        if followingWindowMove?.relocating == true { return }
        if applyPendingSystemAttentionFocus() { return }
        guard let pending = pendingSpaceFocus else { return }
        guard let stackID = spaceManager.spaceStackID(containingSpaceID: pending.spaceID),
              let index = spaceManager.spaceIndex(id: pending.spaceID),
              let switcher = spaceSwitcher,
              let stack = switcher.spaceTopology().stack(id: stackID)
        else {
            pendingSpaceFocus = nil
            followingWindowMove = nil
            return
        }

        guard stack.currentDesktopIndex == index else {
            // A confirmed intermediate hop is still on the way to this focus target. Only
            // discard the request once the coordinator has stopped somewhere else; that is
            // the signal that the user overtook the switch or Dock landed unexpectedly.
            if switcher.isSwitchInFlight(stackID: stackID) { return }
            pendingSpaceFocus = nil
            followingWindowMove = nil
            return
        }
        pendingSpaceFocus = nil
        focusWindow(pending.windowID, inSpaceID: pending.spaceID, command: pending.command)
        if followingWindowMove?.destinationID == pending.spaceID { followingWindowMove = nil }
        delegate?.spaceControllerDidMutateState(self)
    }

    /// Confirmation UI is not part of Debut's managed-window model, but follows the same
    /// notification-gated focus rule as an ordinary cross-Space activation.
    @discardableResult
    private func applyPendingSystemAttentionFocus() -> Bool {
        guard let pending = pendingSystemAttentionFocus else { return false }
        guard let switcher = spaceSwitcher,
              let stack = switcher.spaceTopology().stack(id: pending.location.stackID)
        else {
            pendingSystemAttentionFocus = nil
            focusSystemAttention(windowID: pending.windowID, ownerPID: pending.ownerPID)
            return true
        }
        guard stack.currentDesktopID == pending.location.desktopID else {
            if switcher.isSwitchInFlight(stackID: pending.location.stackID) { return true }
            pendingSystemAttentionFocus = nil
            return true
        }
        pendingSystemAttentionFocus = nil
        // An ignored app's window move ends on this focus, as a tracked one ends on its own.
        if let request = followingWindowMove, request.ignoredSourceID != nil,
           request.windowID == pending.windowID,
           let index = stack.desktopIDs.firstIndex(of: pending.location.desktopID),
           spaceManager.spaceID(stackID: pending.location.stackID, at: index) == request.destinationID {
            followingWindowMove = nil
        }
        focusSystemAttention(windowID: pending.windowID, ownerPID: pending.ownerPID)
        return true
    }

    private func focusSystemAttention(windowID: CGWindowID, ownerPID: pid_t) {
        let trace = windowService.frontProcessWithTrace(windowID: windowID, ownerPID: ownerPID)
        let fronted = trace.accepted
        if fronted {
            scheduleFrontVerification(windowID: windowID, ownerPID: ownerPID)
        } else {
            _ = windowService.activateApp(pid: ownerPID)
        }
        windowService.raiseWindowDeferred(
            windowID: windowID,
            thenMakingKey: trace.pendingKeyWindow
        ) { _, _ in }
        diag.report("overlay_action_attention_focused", details: [
            "windowID": "\(windowID)",
            "ownerPID": "\(ownerPID)",
            "fronted": "\(fronted)",
        ])
    }

    private func focusWindow(
        _ windowID: CGWindowID,
        inSpaceID spaceID: UUID,
        command: FocusCommand = .general
    ) {
        guard let window = spaceManager.allSpaces.first(where: { $0.id == spaceID })?
            .windows.first(where: { $0.windowID == windowID })
        else {
            diag.report("window_focus_skipped", details: [
                "windowID": "\(windowID)",
                "reason": "window_not_managed",
            ])
            return
        }
        let sourceWindowID = spaceManager.activeSpace.windows.first?.windowID
        withheldFront = nil
        let activation = activateOwner(of: window, raising: windowID, inSpaceID: spaceID)
        let outcome = activation.outcome
        if outcome == .refused { pendingPractice = nil }
        if outcome == .withheld, let ownerPID = window.ownerPID {
            scheduleWithheldFrontRetry(windowID: windowID, ownerPID: ownerPID, spaceID: spaceID)
        }
        if outcome.frontedOwner, let ownerPID = window.ownerPID {
            // A request is only worth arming while its report is still to come. Raise-before-reveal
            // usually delivers the report before this deferred step runs, and an answered request
            // left armed reads the next report from the same app as a misreport of this window.
            if focusedWindowID != windowID {
                focusRequest = (windowID: windowID, ownerPID: ownerPID, at: clock())
            }
            scheduleFrontVerification(windowID: windowID, ownerPID: ownerPID)
            if command != .general {
                beginFocusDeliveryVerification(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    spaceID: spaceID,
                    sourceWindowID: sourceWindowID,
                    command: command
                )
            }
        }
        // The window server has already fronted the window; the raise only settles it within its
        // app, so nothing here waits for the app's answer. The verification readback still
        // records what arrived (KHA-856).
        let reportsDelivery = command != .general && window.ownerPID != nil
        let deliveryRevision = focusDeliveryRevision
        windowService.raiseWindowDeferred(
            windowID: windowID,
            thenMakingKey: activation.windowServerTrace?.pendingKeyWindow
        ) { [weak self, diag] raised, keyDelivery in
            self?.focusDeliveryRaiseReturned(revision: deliveryRevision)
            guard reportsDelivery else { return }
            var details = Self.focusDeliveryActionDetails(
                activation, raiseAccepted: raised, keyDelivery: keyDelivery
            )
            details.merge([
                "command": command.rawValue,
                "frontProcessPath": outcome.rawValue,
                "sourceWindowID": sourceWindowID.map(String.init) ?? "none",
                "targetWindowID": "\(windowID)",
            ], uniquingKeysWith: { _, new in new })
            diag.report("window_focus_delivery_action", details: details)
        }
        // The MRU head is a claim that the window took focus. A refused activation produces no
        // report to correct that claim, so it leaves the order alone.
        if outcome.frontedOwner {
            spaceManager.bringWindowToFront(windowID: windowID, inSpaceID: spaceID)
        }
        var focusedDetails = [
            "windowID": "\(windowID)",
            "via": outcome.rawValue,
        ]
        if !outcome.frontedOwner {
            focusedDetails["frontRequestStatus"] = activation.windowServerTrace?
                .frontRequestStatus.map(String.init) ?? "none"
        }
        diag.report("window_focused", details: focusedDetails)
    }

    /// The front-process call reports only that macOS accepted the request. Its existing
    /// readback checks the process, which cannot distinguish Dia's DevTools and browser windows.
    /// This second readback samples the window server's visible order after the event-tap
    /// callback has returned. A missed first delivery is retried once without advancing the MRU.
    private static let maximumFocusDeliveryAttempts = 2

    private static func focusDeliveryActionDetails(
        _ activation: OwnerActivation,
        raiseAccepted: Bool,
        keyDelivery: KeyWindowDelivery?
    ) -> [String: String] {
        guard let trace = activation.windowServerTrace else {
            return [
                "frontRequestAccepted": "false",
                "frontRequestStatus": "not_attempted",
                "keyWindowEventStatus": "not_attempted",
                "processSerialNumberStatus": "not_attempted",
                "raiseAccepted": "\(raiseAccepted)",
            ]
        }
        return [
            "frontProcessSymbolResolved": "\(trace.frontProcessSymbolResolved)",
            "frontRequestAccepted": "\(trace.accepted)",
            "frontRequestStatus": trace.frontRequestStatus.map(String.init) ?? "not_attempted",
            "keyWindowEventStatus": keyDelivery?.diagnosticValue
                ?? trace.keyWindowEventStatus.map(String.init) ?? "not_attempted",
            "keyWindowEventSymbolResolved": "\(trace.keyWindowEventSymbolResolved)",
            "processSerialNumberStatus": trace.processSerialNumberStatus.map(String.init)
                ?? "not_attempted",
            "processSerialNumberSymbolResolved": "\(trace.processSerialNumberSymbolResolved)",
            "raiseAccepted": "\(raiseAccepted)",
        ]
    }

    private func reportFocusDeliveryObservation(
        _ observation: WindowFocusObservation,
        phase: String,
        command: FocusCommand,
        sourceWindowID: CGWindowID?,
        targetWindowID: CGWindowID,
        attempt: Int? = nil
    ) {
        let axFocusedWindowID = observation.axFocusedWindowID.map(String.init) ?? "none"
        let frontmostPID = observation.frontmostApplicationPID.map(String.init) ?? "none"
        let modelFrontWindowID = sourceWindowID.map(String.init) ?? "none"
        let visibleZOrder = observation.visibleWindows
            .map { "\($0.windowID)@\($0.layer)" }
            .joined(separator: ",")
        let windowServerFrontWindowID = observation.frontmostManageableWindowID
            .map(String.init) ?? "none"
        let windowServerTopSurfaceID = observation.visibleWindows.first
            .map { String($0.windowID) } ?? "none"
        var details: [String: String] = [
            "axFocusedWindowID": axFocusedWindowID,
            "command": command.rawValue,
            "frontmostPID": frontmostPID,
            "modelFrontWindowID": modelFrontWindowID,
            "modelOrder": windowOrderDescription(spaceID: spaceManager.activeSpaceID),
            "phase": phase,
            "targetWindowID": "\(targetWindowID)",
            "visibleZOrder": visibleZOrder,
            "windowServerFrontWindowID": windowServerFrontWindowID,
            "windowServerTopSurfaceID": windowServerTopSurfaceID,
        ]
        if let attempt { details["attempt"] = "\(attempt)" }
        diag.report("window_focus_delivery_observed", details: details)

        for surface in observation.visibleWindows {
            let bounds = surface.bounds
            var surfaceDetails = [
                "alpha": String(format: "%.3f", surface.alpha),
                "bounds": String(
                    format: "%.0f,%.0f %.0fx%.0f",
                    bounds.minX, bounds.minY, bounds.width, bounds.height
                ),
                "command": command.rawValue,
                "globalOrder": "\(surface.orderIndex)",
                "layer": "\(surface.layer)",
                "phase": phase,
                "targetWindowID": "\(targetWindowID)",
                "windowID": "\(surface.windowID)",
                "windowTitle": surface.title,
            ]
            if let attempt { surfaceDetails["attempt"] = "\(attempt)" }
            diag.report("window_focus_delivery_surface", details: surfaceDetails)
        }
    }

    private func beginFocusDeliveryVerification(
        windowID: CGWindowID,
        ownerPID: pid_t,
        spaceID: UUID,
        sourceWindowID: CGWindowID?,
        command: FocusCommand
    ) {
        let sourceOwnerPID = sourceWindowID.flatMap { sourceWindowID in
            spaceManager.allSpaces.lazy.flatMap(\.windows)
                .first(where: { $0.windowID == sourceWindowID })?.ownerPID
        }
        focusDeliveryRevision &+= 1
        pendingFocusDelivery = PendingFocusDelivery(
            windowID: windowID,
            ownerPID: ownerPID,
            spaceID: spaceID,
            sourceWindowID: sourceWindowID,
            command: command,
            requiresVisibleWindow: command == .moveFocusedWindow || sourceOwnerPID == ownerPID,
            attempt: 1,
            revision: focusDeliveryRevision
        )
        diag.report("window_focus_delivery_requested", details: [
            "attempt": "1",
            "command": command.rawValue,
            "requiresVisibleWindow": "\(command == .moveFocusedWindow || sourceOwnerPID == ownerPID)",
            "sourceWindowID": sourceWindowID.map(String.init) ?? "none",
            "windowID": "\(windowID)",
        ])
        scheduleFocusDeliveryVerification(revision: focusDeliveryRevision)
    }

    private func focusDeliveryRaiseReturned(revision: UInt) {
        if focusDeliveryRaise.markReturnedFindingVerificationDeferred(revision: revision) {
            scheduleFocusDeliveryVerification(revision: revision)
        }
    }

    private func scheduleFocusDeliveryVerification(revision: UInt) {
        DispatchQueue.main.asyncAfter(deadline: .now() + focusDeliveryVerificationDelay) {
            [weak self] in
            guard self?.pendingFocusDelivery?.revision == revision else { return }
            self?.verifyPendingFocusDelivery()
        }
    }

    /// Invocable by tests without waiting for wall time. Production always reaches this from the
    /// delayed main-queue hop above and reads WindowServer state directly; tests can substitute a
    /// deterministic probe for the process/focused-window half of that readback.
    @discardableResult
    func verifyPendingFocusDelivery() -> Bool {
        guard let request = pendingFocusDelivery else { return false }
        let revision = request.revision
        // Apps such as Mail take ~280 ms to handle the raise and reorder their windows only then.
        // Reading the order before that saw the old window, resent the raise behind the first
        // one in the app's queue and reported a switch that landed as failed (KHA-1453).
        guard focusDeliveryRaise.hasReturnedElseDeferVerification(revision: revision) else { return true }
        let ownerPID = request.ownerPID
        if let focusDeliveryProbe {
            focusDeliveryProbe(ownerPID) { [weak self] frontmostPID, focusedWindowID in
                guard let self else { return }
                self.finishFocusDeliveryVerification(
                    revision: revision,
                    frontmostPID: frontmostPID,
                    focusedWindowID: focusedWindowID,
                    observation: self.windowService.focusObservation(ownerPID: ownerPID)
                )
            }
        } else {
            let observation = windowService.focusObservation(ownerPID: ownerPID)
            finishFocusDeliveryVerification(
                revision: revision,
                frontmostPID: observation.frontmostApplicationPID,
                focusedWindowID: observation.axFocusedWindowID,
                observation: observation
            )
        }
        return true
    }

    private func finishFocusDeliveryVerification(
        revision: UInt,
        frontmostPID: pid_t?,
        focusedWindowID: CGWindowID?,
        observation: WindowFocusObservation
    ) {
        guard var request = pendingFocusDelivery, request.revision == revision else { return }
        reportFocusDeliveryObservation(
            observation,
            phase: "verification",
            command: request.command,
            sourceWindowID: request.sourceWindowID,
            targetWindowID: request.windowID,
            attempt: request.attempt
        )
        let processArrived = frontmostPID == request.ownerPID
        let visibleFrontWindowID = observation.frontmostManageableWindowID
        let visibleWindowArrived = visibleFrontWindowID == request.windowID
        if processArrived, !request.requiresVisibleWindow || visibleWindowArrived {
            pendingFocusDelivery = nil
            if visibleWindowArrived, focusRequest?.windowID == request.windowID {
                focusRequest = nil
            }
            // The app's own report of this raise can lag or name the window it left, and the
            // next window move would take that one (KHA-837). The window server putting the
            // target in front is the live answer.
            if visibleWindowArrived { cacheAcceptedFocus(windowID: request.windowID) }
            diag.report("window_focus_delivery_confirmed", details: [
                "attempt": "\(request.attempt)",
                "command": request.command.rawValue,
                "focusedWindowID": focusedWindowID.map(String.init) ?? "none",
                "visibleFrontWindowID": visibleFrontWindowID.map(String.init) ?? "none",
                "windowID": "\(request.windowID)",
            ])
            return
        }

        guard request.attempt < Self.maximumFocusDeliveryAttempts else {
            pendingFocusDelivery = nil
            if focusRequest?.windowID == request.windowID { focusRequest = nil }
            let showingSpaceIDs = Set(
                spaceManager.connectedSpaceStacks.map(\.activeSpaceID)
            )
            let observedWindowID = request.requiresVisibleWindow
                ? visibleFrontWindowID
                : focusedWindowID
            let restoredWindowID = (frontmostPID == request.ownerPID ? observedWindowID : nil)
                .flatMap { windowID in
                    guard let spaceID = spaceOwningWindow(windowID: windowID),
                          showingSpaceIDs.contains(spaceID)
                    else { return nil }
                    return windowID
                } ?? request.sourceWindowID
            if let restoredWindowID,
               let restoredSpaceID = spaceOwningWindow(windowID: restoredWindowID) {
                spaceManager.bringWindowToFront(
                    windowID: restoredWindowID,
                    inSpaceID: restoredSpaceID
                )
                delegate?.spaceControllerDidMutateState(self)
            }
            diag.report("window_focus_delivery_failed", details: [
                "attempts": "\(request.attempt)",
                "command": request.command.rawValue,
                "frontmostPID": frontmostPID.map(String.init) ?? "none",
                "focusedWindowID": focusedWindowID.map(String.init) ?? "none",
                "visibleFrontWindowID": visibleFrontWindowID.map(String.init) ?? "none",
                "restoredWindowID": restoredWindowID.map(String.init) ?? "none",
                "windowID": "\(request.windowID)",
            ])
            return
        }

        request.attempt += 1
        focusDeliveryRevision &+= 1
        request.revision = focusDeliveryRevision
        pendingFocusDelivery = request
        issueFocusDeliveryRetry(
            request,
            reason: "verification_mismatch",
            frontmostPID: frontmostPID,
            focusedWindowID: focusedWindowID,
            visibleFrontWindowID: visibleFrontWindowID
        )
    }

    private func issueFocusDeliveryRetry(
        _ request: PendingFocusDelivery,
        reason: String,
        frontmostPID: pid_t? = nil,
        focusedWindowID: CGWindowID? = nil,
        visibleFrontWindowID: CGWindowID? = nil
    ) {
        guard let window = spaceManager.allSpaces.first(where: { $0.id == request.spaceID })?
            .windows.first(where: { $0.windowID == request.windowID })
        else {
            pendingFocusDelivery = nil
            return
        }
        let activation = activateOwner(of: window, raising: request.windowID,
                                       inSpaceID: request.spaceID)
        let outcome = activation.outcome
        if outcome.frontedOwner {
            focusRequest = (windowID: request.windowID, ownerPID: request.ownerPID, at: clock())
            scheduleFrontVerification(windowID: request.windowID, ownerPID: request.ownerPID)
        }
        windowService.raiseWindowDeferred(
            windowID: request.windowID,
            thenMakingKey: activation.windowServerTrace?.pendingKeyWindow
        ) { [weak self, diag] raised, keyDelivery in
            self?.focusDeliveryRaiseReturned(revision: request.revision)
            var details = Self.focusDeliveryActionDetails(
                activation, raiseAccepted: raised, keyDelivery: keyDelivery
            )
            details.merge([
                "attempt": "\(request.attempt)",
                "command": request.command.rawValue,
                "frontmostPID": frontmostPID.map(String.init) ?? "none",
                "focusedWindowID": focusedWindowID.map(String.init) ?? "none",
                "visibleFrontWindowID": visibleFrontWindowID.map(String.init) ?? "none",
                "reason": reason,
                "via": outcome.rawValue,
                "windowID": "\(request.windowID)",
            ], uniquingKeysWith: { _, new in new })
            diag.report("window_focus_delivery_retried", details: details)
        }
        scheduleFocusDeliveryVerification(revision: request.revision)
    }

    private func retryUnconfirmedFocusDelivery(for command: FocusCommand) -> Bool {
        guard var request = pendingFocusDelivery, request.command == command else { return false }
        focusDeliveryRevision &+= 1
        request.revision = focusDeliveryRevision
        request.attempt = min(request.attempt + 1, Self.maximumFocusDeliveryAttempts)
        pendingFocusDelivery = request
        issueFocusDeliveryRetry(request, reason: "repeated_shortcut")
        return true
    }

    /// How long to leave the window server to apply a front request before reading back who is in
    /// front. Nothing announces the request being applied, and it is not applied on the calling
    /// thread, so this is the one place a single deferred read stands in for an event.
    private static let frontVerificationDelay: TimeInterval = 0.3

    /// Nothing announces the Dock finishing the slide that refused the first request, so one
    /// deferred attempt stands in for that event.
    private static let withheldFrontRetryDelay: TimeInterval = 0.2

    private func scheduleWithheldFrontRetry(windowID: CGWindowID, ownerPID: pid_t, spaceID: UUID) {
        withheldFront = (windowID: windowID, ownerPID: ownerPID, spaceID: spaceID)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.withheldFrontRetryDelay) {
            [weak self] in
            guard let self, self.withheldFront?.windowID == windowID else { return }
            self.retryWithheldFront()
        }
    }

    /// Fronts a window whose first request the window server refused, through the window server
    /// only, and only while its desktop is still the one showing.
    @discardableResult
    func retryWithheldFront() -> Bool {
        guard let request = withheldFront else { return false }
        withheldFront = nil
        guard spaceManager.activeSpaceID == request.spaceID,
              spaceManager.allSpaces.first(where: { $0.id == request.spaceID })?
                .windows.contains(where: { $0.windowID == request.windowID }) == true
        else {
            diag.report("window_front_retry_dropped", details: [
                "windowID": "\(request.windowID)",
            ])
            return false
        }
        let trace = windowService.frontWindowWithTrace(
            windowID: request.windowID,
            ownerPID: request.ownerPID
        )
        diag.report("window_front_retried", details: [
            "windowID": "\(request.windowID)",
            "accepted": "\(trace.accepted)",
            "frontRequestStatus": trace.frontRequestStatus.map(String.init) ?? "none",
        ])
        guard trace.accepted else {
            pendingPractice = nil
            return false
        }
        if focusedWindowID != request.windowID {
            focusRequest = (windowID: request.windowID, ownerPID: request.ownerPID, at: clock())
        }
        scheduleFrontVerification(windowID: request.windowID, ownerPID: request.ownerPID)
        spaceManager.bringWindowToFront(windowID: request.windowID, inSpaceID: request.spaceID)
        delegate?.spaceControllerDidMutateState(self)
        return true
    }

    private func scheduleFrontVerification(windowID: CGWindowID, ownerPID: pid_t) {
        pendingFront = (windowID: windowID, ownerPID: ownerPID)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.frontVerificationDelay) {
            [weak self] in
            // A newer focus has its own check pending; verifying it on this one's deadline would
            // read the front before the window server had the chance to move it.
            guard let self, self.pendingFront?.windowID == windowID else { return }
            self.verifyPendingFront()
        }
    }

    /// Reads back whether the process Debut fronted is actually in front, and reports when it is
    /// not. Returns nil when there was no request outstanding.
    ///
    /// This exists because every other signal says the switch worked: `frontWindow` returns
    /// success for a request the window server accepts and then does not honour, so an activation
    /// that does nothing is indistinguishable in the log from one that works.
    @discardableResult
    func verifyPendingFront() -> Bool? {
        guard let request = pendingFront else { return nil }
        pendingFront = nil
        let practice = pendingPractice
        pendingPractice = nil
        guard let frontmost = windowService.frontmostApplicationPID() else { return nil }
        guard frontmost != request.ownerPID else {
            if practice?.windowID == request.windowID, let practice {
                onPracticeVerified?(practice.practice)
                onTutorialSelectionVerified?(request.windowID, practice.practice)
            }
            return true
        }
        diag.report("window_front_not_taken", details: [
            "windowID": "\(request.windowID)",
            "requested": "\(request.ownerPID)",
            "frontmost": "\(frontmost)",
        ])
        DevelopmentHealthRecorder.shared?.frontNotTaken(windowID: request.windowID)
        return false
    }

    /// How long an unanswered focus request keeps applying. The report it causes normally lands
    /// within a few tens of milliseconds; this only stops a request nothing ever answers from
    /// misreading a later click as Debut's own.
    private static let focusRequestFailsafe: TimeInterval = 1

    /// How the owning process was brought to the front, or that nothing would take it.
    private enum ActivationOutcome: String {
        case windowServer
        case appKitProcess
        case appKitBundle
        case withheld
        case refused

        var frontedOwner: Bool { self != .withheld && self != .refused }
    }

    private struct OwnerActivation: Sendable {
        let outcome: ActivationOutcome
        let windowServerTrace: FrontWindowDeliveryTrace?
    }

    /// Brings `window`'s process to the front, preferring the window server's own front-process
    /// call over AppKit's.
    ///
    /// `NSRunningApplication.activate()` became an advisory request in macOS 14 and macOS
    /// declines it for a background regular application. Debut became one when it gained a Dock
    /// icon, and since its overlay is a borderless status-level window that never takes
    /// activation, every request was made from the background and refused — the MRU moved while
    /// the app stayed put. The window server call is not advisory and names the window, so the
    /// chosen window arrives frontmost rather than whichever the app last used.
    ///
    /// AppKit remains the fallback: the private symbols may not resolve, and a window the server
    /// has already forgotten is refused. Both leave a stale-but-running app reachable.
    ///
    /// The window is not made key here: pass the trace's `pendingKeyWindow` to the raise that
    /// must follow.
    @discardableResult
    private func activateOwner(of window: SpaceWindow,
                               raising windowID: CGWindowID? = nil,
                               inSpaceID spaceID: UUID? = nil) -> OwnerActivation {
        if let ownerPID = window.ownerPID {
            if let windowID {
                let trace = windowService.frontProcessWithTrace(
                    windowID: windowID,
                    ownerPID: ownerPID
                )
                if trace.accepted {
                    return OwnerActivation(outcome: .windowServer, windowServerTrace: trace)
                }
                // AppKit activation fronts the app's own key window, and macOS then shows that
                // window's desktop: a refusal right after a switch would undo the switch.
                if let spaceID, ownerHasWindow(ownerPID: ownerPID, outside: spaceID) {
                    return OwnerActivation(outcome: .withheld, windowServerTrace: trace)
                }
                if windowService.activateApp(pid: ownerPID) {
                    return OwnerActivation(outcome: .appKitProcess, windowServerTrace: trace)
                }
                let bundleAccepted = windowService.activateApp(bundleID: window.ownerBundleID)
                return OwnerActivation(
                    outcome: bundleAccepted ? .appKitBundle : .refused,
                    windowServerTrace: trace
                )
            }
            if windowService.activateApp(pid: ownerPID) {
                return OwnerActivation(outcome: .appKitProcess, windowServerTrace: nil)
            }
        }
        return OwnerActivation(
            outcome: windowService.activateApp(bundleID: window.ownerBundleID)
                ? .appKitBundle : .refused,
            windowServerTrace: nil
        )
    }

    private func ownerHasWindow(ownerPID: pid_t, outside spaceID: UUID) -> Bool {
        spaceManager.allSpaces.contains { space in
            space.id != spaceID && space.windows.contains { $0.ownerPID == ownerPID }
        }
    }

    /// Adopts the desktop currently showing as the active space.
    ///
    /// The user can switch desktop without Debut — Mission Control, Control+Arrow, or
    /// clicking a window on another desktop all do it — and until this runs, Debut's active
    /// space is simply wrong. Call it whenever macOS reports the active Space changed.
    public func syncActiveSpaceWithCurrentDesktop() {
        guard let topology = spaceSwitcher?.spaceTopology(),
              let stack = topology.stack(id: spaceManager.selectedSpaceStackID),
              let index = stack.currentDesktopIndex,
              let spaceID = spaceManager.spaceID(stackID: stack.id, at: index),
              spaceID != spaceManager.activeSpaceID
        else { return }
        previousSpaceID = spaceManager.activeSpaceID
        spaceManager.activateSpace(id: spaceID)
        diag.report("active_space_synced", details: [
            "to": spaceLabel(forID: spaceID),
            "reason": "desktop_changed_externally",
        ])
        delegate?.spaceControllerDidMutateState(self)
        delegate?.spaceControllerDidSwitchSpace(self)
    }

    /// Position-based label for a space, e.g. "Space 2". Used for diagnostics only.
    private func spaceLabel(forID id: UUID) -> String {
        guard let index = spaceManager.spaceIndex(id: id),
              let stackID = spaceManager.spaceStackID(containingSpaceID: id),
              let stack = spaceManager.spaceStacks.first(where: { $0.id == stackID })
        else { return "?" }
        return "\(stack.displayName) Space \(index + 1)"
    }

    /// - Parameter focusesWindow: When false the desktop moves without Debut focusing anything,
    ///   leaving the choice of frontmost app to macOS. Debut's own focus lands within a few
    ///   milliseconds of the Space flip, so the two race, and `recordWindowActivation` writes a
    ///   lost race into the space's MRU head — which makes a single loss permanent.
    public func switchToSpace(id targetID: UUID, raiseWindowID: CGWindowID? = nil,
                              focusesWindow: Bool = true,
                              trigger: SpaceSwitchTrigger = .request) {
        performSpaceSwitch(
            id: targetID,
            raiseWindowID: raiseWindowID,
            focusesWindow: focusesWindow,
            command: .general,
            trigger: trigger
        )
    }

    private func performSpaceSwitch(
        id targetID: UUID,
        raiseWindowID: CGWindowID? = nil,
        focusesWindow: Bool = true,
        command: FocusCommand,
        trigger: SpaceSwitchTrigger,
        usesSystemSwitch: Bool = false
    ) {
        let swipes = fasterDesktopSwitchingEnabled && !usesSystemSwitch
        let targetSpace = spaceManager.allSpaces.first(where: { $0.id == targetID })
        let workload = PerformanceWorkload(
            spaces: spaceManager.spaces.count,
            windows: targetSpace?.windows.count ?? 0
        )
        let performanceID = PerformanceRecorder.shared.begin(.spaceSwitch, workload: workload)
        defer { PerformanceRecorder.shared.end(performanceID) }

        let previousID = spaceManager.activeSpaceID
        var desktopIsSettling = false

        // Resolved before the switch because the destination's front process has to be seeded
        // while its desktop is still hidden — see `seedFrontProcess`.
        let fallbackFocusWindowID = targetSpace?.windows.first?.windowID
        let focusWindowID = focusesWindow ? raiseWindowID ?? fallbackFocusWindowID : nil

        if previousID != targetID {
            let fromLabel = spaceLabel(forID: previousID)
            let toLabel = spaceLabel(forID: targetID)

            self.previousSpaceID = previousID
            if swipes {
                spaceManager.activateSpace(id: targetID)
            }

            // The space's windows already live on the target desktop, so macOS reveals all
            // of them in one composited transition. The surface architecture instead covered
            // the screen and AX-raised each window in turn, and that staggered raise is the
            // flash this migration exists to remove — so there is deliberately no per-window
            // raise here.
            let raiseID = PerformanceRecorder.shared.begin(
                .spaceRaise,
                workload: .init(windows: targetSpace?.windows.count ?? 0)
            )
            if let index = spaceManager.spaceIndex(id: targetID),
               let stackID = spaceManager.spaceStackID(containingSpaceID: targetID),
               let location = spaceSwitcher?.spaceTopology().stack(id: stackID)?.location(at: index),
               let switcher = spaceSwitcher {
                if let focusWindowID {
                    // The raise below is what macOS answers with a focus report, so the intent is
                    // recorded here rather than by the focus step that runs once the desktop settles.
                    armFocusRequest(forWindow: focusWindowID, inSpaceID: targetID)
                    prepareHiddenDesktop(forWindow: focusWindowID, inSpaceID: targetID,
                                         desktopID: location.desktopID, switcher: switcher)
                }
                if swipes {
                    desktopIsSettling = switcher.switchToDesktop(location)
                } else {
                    desktopIsSettling = switcher.switchToDesktopWithSystemAnimation(location)
                    if desktopIsSettling {
                        diag.report("system_desktop_switch_requested", details: [
                            "space": spaceLabel(forID: targetID),
                            "windowID": focusWindowID.map(String.init) ?? "none",
                        ])
                    }
                }
            }
            _ = PerformanceRecorder.shared.end(raiseID)

            lastIssuedSwitch = IssuedSpaceSwitch(
                originID: previousID,
                destinationID: targetID,
                trigger: trigger,
                focusesWindow: focusWindowID != nil,
                issuedAt: clock()
            )
            diag.report("space_switched", details: [
                "from": fromLabel,
                "to": toLabel,
                "trigger": trigger.rawValue,
                "focusesWindow": "\(focusWindowID != nil)",
                "windowsInTarget": "\(targetSpace?.windows.count ?? 0)",
            ])
        }

        // Focus the selected window and activate its app (single activation, no flash).
        // A desktop still settling cannot be focused yet — see `applyPendingSpaceFocus`.
        if let focusWindowID {
            if desktopIsSettling {
                pendingSpaceFocus = (
                    spaceID: targetID,
                    windowID: focusWindowID,
                    command: command
                )
            } else {
                pendingSpaceFocus = nil
                focusWindow(focusWindowID, inSpaceID: targetID, command: command)
            }
        } else {
            // A focus queued by an earlier switch to this same space would otherwise still fire.
            pendingSpaceFocus = nil
        }

        delegate?.spaceControllerDidMutateState(self)
        delegate?.spaceControllerDidSwitchSpace(self)
    }

    /// Puts the chosen window in front on the destination desktop before it is revealed.
    ///
    /// A Space keeps its own front-process memory, so a switch reveals whichever app was last
    /// frontmost *there*, and inside that app whichever window was last raised. Debut's focus
    /// then reorders in front of the user — the chosen window arrives second, after a visible
    /// flash of the one they did not choose, for the whole length of an animated slide. Focus
    /// itself still cannot be moved early: it would land on the desktop being left.
    ///
    /// Both halves can happen in advance. Seeding the front-process memory the reveal reads
    /// from settles the app. Raising the window through the Accessibility element Debut kept
    /// while that desktop was showing settles the window within its app, without switching
    /// desktops; measured in Tart, it was the only request made from another desktop that did.
    /// A window never seen on a showing desktop has no kept element, so it is raised on arrival
    /// as before.
    private func armFocusRequest(forWindow windowID: CGWindowID, inSpaceID spaceID: UUID) {
        guard let ownerPID = spaceManager.allSpaces.first(where: { $0.id == spaceID })?
            .windows.first(where: { $0.windowID == windowID })?.ownerPID
        else { return }
        focusRequest = (windowID: windowID, ownerPID: ownerPID, at: clock())
    }

    /// Raising before the reveal is worth a short wait, or the desktop shows the wrong window
    /// first. Apps answer in 1-15ms; past this the wait would itself be a visible stall.
    private static let raiseBeforeRevealLimit = DispatchTimeInterval.milliseconds(50)

    private func prepareHiddenDesktop(forWindow windowID: CGWindowID, inSpaceID spaceID: UUID,
                                      desktopID: CGSSpaceID, switcher: any SpaceSwitching) {
        let raised = windowService.raiseTrackedWindow(
            windowID: windowID, waitingAtMost: Self.raiseBeforeRevealLimit
        )
        diag.report("space_window_raised_before_reveal", details: [
            "windowID": "\(windowID)",
            "accepted": raised.map(String.init) ?? "unanswered",
        ])
        seedFrontProcess(forWindow: windowID, inSpaceID: spaceID, desktopID: desktopID,
                         switcher: switcher)
    }

    private func seedFrontProcess(forWindow windowID: CGWindowID, inSpaceID spaceID: UUID,
                                  desktopID: CGSSpaceID, switcher: any SpaceSwitching) {
        guard let window = spaceManager.allSpaces.first(where: { $0.id == spaceID })?
            .windows.first(where: { $0.windowID == windowID }),
              let ownerPID = window.ownerPID
        else { return }
        let seeded = switcher.setFrontProcess(pid: ownerPID, onDesktop: desktopID)
        // Durable: a rejected seed fails silently and shows up only as the flash it was meant to
        // remove, so a live session has to be able to answer this after the fact.
        diag.report("space_front_process_seeded", details: [
            "windowID": "\(windowID)",
            "ownerPID": "\(ownerPID)",
            "accepted": "\(seeded)",
        ])
    }

    // MARK: - Window ownership

    /// Rebuilds assignments in a local value so discovery diagnostics can read
    /// the controller's current state without overlapping an inout access to
    /// `spaceManager`. Assign only after discovery has completed successfully.
    /// Rebuilds assignments from what macOS reports now, through the same desktop-qualified
    /// reconciliation launch uses. Desktops, the one showing and focus are left alone.
    func rebuildWindowCache(using discovery: WindowDiscoveryService) {
        discovery.resetWindowTracking()
        reconcileSpacesWithDesktops()
        var rebuiltManager = spaceManager
        rebuiltManager.clearWindowAssignments()
        discovery.reconcileWindows(&rebuiltManager)
        spaceManager = rebuiltManager
        selectedSpaceIndex = spaceManager.spaceIndex(id: spaceManager.activeSpaceID) ?? 0
        selectedWindowIndex = 0
    }

    public func spaceOwningWindow(windowID: CGWindowID) -> UUID? {
        spaceManager.spaceContainingWindow(windowID: windowID)
    }

    private func ownerPID(ofWindow windowID: CGWindowID) -> pid_t? {
        spaceManager.allSpaces.lazy.flatMap(\.windows)
            .first(where: { $0.windowID == windowID })?.ownerPID
    }

    /// Credits a focus report to the window Debut asked for, when that report is the answer to
    /// the request rather than a choice of the user's.
    ///
    /// Fronting a process names a window, but macOS reports focus on whichever of that app's
    /// windows it settles on, and for a multi-window app that is regularly one on another space.
    /// Read literally it is a user activation of a window the user never touched, so it takes the
    /// MRU head and the next Option-Tab offers a window on a space they were never on — while the
    /// window actually in front is now second, which is why a tap could also do nothing at all.
    /// Debut knows which window it asked for and does not have to divine it from the report.
    ///
    /// One-shot: the app's own later moves between its windows are real choices and stay theirs.
    private func creditedActivation(of reportedWindowID: CGWindowID) -> CGWindowID {
        guard let request = focusRequest else { return reportedWindowID }
        guard clock().timeIntervalSince(request.at) < Self.focusRequestFailsafe else {
            focusRequest = nil
            return reportedWindowID
        }
        guard let ownerPID = spaceManager.allSpaces.lazy.flatMap(\.windows)
            .first(where: { $0.windowID == reportedWindowID })?.ownerPID
        else { return reportedWindowID }
        focusRequest = nil
        guard ownerPID == request.ownerPID, reportedWindowID != request.windowID else {
            return reportedWindowID
        }
        diag.report("window_activation_recredited", details: [
            "reported": "\(reportedWindowID)",
            "credited": "\(request.windowID)",
            "ownerPID": "\(ownerPID)",
        ])
        return request.windowID
    }

    // finishReveal raises the app's other windows here, and apps such as Mail report focus on
    // each. Recording those put every Mail window ahead of Dia, so Command-Tab after Option-E
    // stayed in Mail (KHA-1450).
    private func isApplicationRevealCompanion(_ windowID: CGWindowID) -> Bool {
        guard let companions = applicationRevealCompanions else { return false }
        guard clock().timeIntervalSince(companions.at) < Self.focusRequestFailsafe else {
            applicationRevealCompanions = nil
            return false
        }
        return companions.windowIDs.contains(windowID)
    }

    public func recordWindowActivation(
        windowID reportedWindowID: CGWindowID,
        evidence: WindowActivationEvidence = .observed
    ) {
        if isApplicationRevealCompanion(reportedWindowID) {
            diag.report("window_activation_ignored", details: [
                "reason": "application_reveal_companion",
                "windowID": "\(reportedWindowID)",
            ])
            return
        }
        let windowID = creditedActivation(of: reportedWindowID)
        if evidence == .inferredFromWindowOrder,
           let acceptedWindowID = focusedWindowID,
           acceptedWindowID != windowID,
           let inferredOwnerPID = ownerPID(ofWindow: windowID),
           ownerPID(ofWindow: acceptedWindowID) == inferredOwnerPID {
            diag.report("window_activation_inference_ignored", details: [
                "acceptedWindowID": "\(acceptedWindowID)",
                "inferredWindowID": "\(windowID)",
                "ownerPID": "\(inferredOwnerPID)",
            ])
            return
        }
        let ownerSpaceID = spaceOwningWindow(windowID: windowID)
        let desktopLocation = spaceSwitcher.flatMap { switcher in
            switcher.desktopLocation(forWindow: windowID)
                ?? switcher.allDesktopsWindowLocations(
                    among: [windowID], in: switcher.spaceTopology())[windowID]
        }
        let stackID = desktopLocation?.stackID ?? ownerSpaceID.flatMap {
            spaceManager.spaceStackID(containingSpaceID: $0)
        }

        // Window focus and the active-space notification are delivered independently. While
        // Debut is chaining adjacent Dock gestures, macOS briefly focuses the leading window
        // on every desktop it crosses. Those are transition side effects, not user choices.
        // A positively located candidate is retained because it may be the final desktop's
        // real focus arriving just before the completion notification.
        if let stackID, spaceSwitcher?.isSwitchInFlight(stackID: stackID) == true {
            pendingExternalDesktopActivations.removeValue(forKey: stackID)
            if desktopLocation != nil {
                deferredSwitchActivations[stackID] = windowID
            }
            diag.report("window_activation_deferred", level: .transient, details: [
                "stackID": stackID,
                "windowID": "\(windowID)",
            ])
            return
        }

        // AX callbacks are asynchronous and can arrive after a route has already left the
        // desktop where focus changed. A positively located window cannot genuinely be
        // focused unless its desktop is showing, so this mismatch identifies stale delivery.
        if let desktopLocation,
           let showingDesktopID = spaceSwitcher?.spaceTopology()
               .stack(id: desktopLocation.stackID)?.currentDesktopID,
           showingDesktopID != desktopLocation.desktopID {
            pendingExternalDesktopActivations[desktopLocation.stackID] =
                PendingExternalDesktopActivation(
                    windowID: windowID,
                    location: desktopLocation,
                    sourceDesktopID: showingDesktopID,
                    observedAt: clock()
                )
            diag.report("window_activation_deferred", level: .transient, details: [
                "reason": "desktop_change_pending",
                "stackID": desktopLocation.stackID,
                "windowID": "\(windowID)",
            ])
            return
        }
        if let desktopLocation {
            pendingExternalDesktopActivations.removeValue(forKey: desktopLocation.stackID)
        }

        if pendingFocusDelivery?.windowID == reportedWindowID,
           pendingFocusDelivery?.requiresVisibleWindow == false {
            let request = pendingFocusDelivery
            pendingFocusDelivery = nil
            diag.report("window_focus_delivery_confirmed", details: [
                "attempt": "\(request?.attempt ?? 1)",
                "command": request?.command.rawValue ?? FocusCommand.general.rawValue,
                "source": "focus_observer",
                "windowID": "\(reportedWindowID)",
            ])
        }

        // A window cannot take focus on a desktop that is not showing, so the desktop is
        // already right here and only the assignment can be wrong. Debut used to answer a
        // cross-space activation by switching spaces, which now means switching desktops,
        // and that fought the user in a loop: the switch changed the Space, the Space
        // change resynced the active space, and the next focus event switched back.
        //
        // Only a positive answer moves a window that already belongs somewhere, and silence
        // is not one: a window SkyLight places on no desktop keeps its assignment for a later
        // real answer to correct. A window on every desktop is a positive answer, though — it
        // is on the one showing, and the user just focused it there (KHA-853).
        let desktopSpaceID = desktopLocation.flatMap {
            spaceManager.spaceID(stackID: $0.stackID, at: $0.index)
        }
        let targetSpaceID = desktopSpaceID ?? ownerSpaceID ?? spaceManager.activeSpaceID

        if !isSpaceManagerVisible, let stackID = desktopLocation?.stackID {
            spaceManager.selectSpaceStack(id: stackID)
        }

        if ownerSpaceID == targetSpaceID {
            if desktopLocation == nil, !isSpaceManagerVisible {
                adoptStageOfShowingFullscreenWindow(windowID, spaceID: targetSpaceID)
            }
            cacheAcceptedFocus(windowID: windowID)
            spaceManager.bringWindowToFront(windowID: windowID, inSpaceID: targetSpaceID)
            // The MRU head decides what every switch offers next, and this is the path that moves
            // it most. Leaving it silent made a wrong order unreadable from a finished session:
            // the log showed the command that ran and never the order it left behind.
            diag.report("window_activation_recorded", details: [
                "windowID": "\(windowID)",
                "reported": "\(reportedWindowID)",
                "evidence": evidence.rawValue,
                "space": spaceLabel(forID: targetSpaceID),
                "order": windowOrderDescription(spaceID: targetSpaceID),
            ])
            delegate?.spaceControllerDidMutateState(self)
            return
        }

        if let ownerSpaceID,
           let window = spaceManager.allSpaces.first(where: { $0.id == ownerSpaceID })?
               .windows.first(where: { $0.windowID == windowID }) {
            diag.report("window_reassigned", details: [
                "windowID": "\(windowID)",
                "bundleID": window.ownerBundleID,
                "windowTitle": window.windowTitle,
                "fromSpace": spaceLabel(forID: ownerSpaceID),
                "toSpace": spaceLabel(forID: targetSpaceID),
                "reason": "activated_on_other_desktop",
            ])
            spaceManager.removeLiveWindowFromAllSpaces(windowID: windowID)
            spaceManager.addWindow(window, toSpaceID: targetSpaceID)
        } else if let ownerPID = windowService.windowOwnerPID(windowID: windowID),
                  let info = windowService.listWindows(ownerPIDs: [ownerPID])
                      .first(where: { $0.windowID == windowID }),
                  !excludedBundleIDs.contains(info.ownerBundleID) {
            // A destroy notification is the strongest evidence Debut ever gets, and CG keeps the
            // dead window's surface listed for the rest of its process's life, so a focus report
            // naming it arrives with the raw list still agreeing. Admitting on that agreement
            // resurrects the window as a fresh assignment, which only the opportunistic
            // `vanished` sweep can undo — the card appears, then disappears seconds later.
            if delegate?.spaceController(self, isWindowRetired: windowID, ownerPID: info.ownerPID)
                == true {
                diag.report("window_activation_ignored", details: [
                    "reason": "retired",
                    "windowID": "\(windowID)",
                    "bundleID": info.ownerBundleID,
                    "ownerPID": "\(info.ownerPID)",
                ])
                return
            }
            // Genuinely new — "code ." opening a window while the app's other windows sit
            // on another desktop. Discovery filters its own snapshots, but this list is raw:
            // activation is the one admission path that has to ask the question itself.
            spaceManager.addWindow(
                SpaceWindow(
                    windowID: info.windowID,
                    ownerBundleID: info.ownerBundleID,
                    ownerName: info.ownerName,
                    windowTitle: info.title,
                    ownerPID: info.ownerPID
                ),
                toSpaceID: targetSpaceID
            )
            diag.report("window_assigned", details: [
                "windowID": "\(windowID)",
                "bundleID": info.ownerBundleID,
                "windowTitle": info.title,
                "toSpace": spaceLabel(forID: targetSpaceID),
                "reason": "activated",
            ])
            // Discovery arms what its own reconciliation finds; this window arrived between
            // snapshots, so without this it never gets a destroy notification and its
            // assignment survives it.
            delegate?.spaceController(self, didAdmitWindow: windowID, ownerPID: info.ownerPID)
        } else {
            return
        }

        cacheAcceptedFocus(windowID: windowID)
        spaceManager.bringWindowToFront(windowID: windowID, inSpaceID: targetSpaceID)
        delegate?.spaceControllerDidMutateState(self)
    }

    /// A fullscreen window has a Space of its own, and macOS showing it reports no desktop, so
    /// the model stayed on whichever desktop showed last. Reached through Debut, the switch to
    /// the window's stage already moved the model there; reached any other way — the Dock, a
    /// link, a swipe — Command-Tab kept offering the desktop left behind (KHA-829). The focused
    /// window is the positive evidence the missing desktop answer is not: only its own Space
    /// showing moves the model, never a window that merely lacks a single desktop.
    private func adoptStageOfShowingFullscreenWindow(_ windowID: CGWindowID, spaceID: UUID) {
        guard let switcher = spaceSwitcher,
              let stackID = spaceManager.spaceStackID(containingSpaceID: spaceID),
              let previousID = spaceManager.connectedSpaceStacks
                  .first(where: { $0.id == stackID })?.activeSpaceID,
              previousID != spaceID,
              let stack = switcher.spaceTopology().stack(id: stackID),
              stack.currentDesktopIndex == nil,
              let showingSpaceID = stack.currentDesktopID,
              switcher.spaces(forWindow: windowID).contains(showingSpaceID)
        else { return }
        spaceManager.selectSpaceStack(id: stackID)
        spaceManager.activateSpace(id: spaceID)
        previousSpaceID = previousID
        diag.report("active_space_synced", details: [
            "to": spaceLabel(forID: spaceID),
            "reason": "fullscreen_window_focused",
            "windowID": "\(windowID)",
        ])
        delegate?.spaceControllerDidSwitchSpace(self)
    }

    /// Discovery never observes Debut's own process, so a click into Settings produced no focus
    /// report and the MRU kept naming the window the user had left. AppKit's key-window change is
    /// that report for Debut's own windows. Only a window the switchers already offer counts: the
    /// overlay or onboarding taking key must not be admitted through the activation path.
    public func recordOwnWindowBecameKey(windowID: CGWindowID) {
        guard spaceOwningWindow(windowID: windowID) != nil else { return }
        recordWindowActivation(windowID: windowID)
    }

    /// Only cache focus after the callback survives the stale-switch, cycle, retired-window,
    /// and exclusion checks above. Those callbacks can name a window that is no longer focused.
    private func cacheAcceptedFocus(windowID: CGWindowID) {
        DevelopmentHealthRecorder.shared?.focusAccepted(windowID: windowID)
        if let previous = focusedWindowID, previous != windowID {
            capturePreviewInBackground(previous, reason: "focus_left", settled: true)
        }
        if focusedWindowID != windowID {
            previewFreshness.recordFocusChange()
            capturePreviewInBackground(windowID, reason: "focus_arrived", settled: false)
        }
        focusedWindowID = windowID
        focusedWindowFrame = windowFrames[windowID]
        focusedWindowIsFullscreen = focusedWindowFrame.map(Self.frameFillsScreen) ?? false
    }

    public func updateFrontmostApp(
        bundleID: String?,
        source: FrontmostAppObservationSource = .workspaceActivation
    ) {
        frontmostAppBundleID = bundleID
        frontmostAppIsExcluded = bundleID.map(excludedBundleIDs.contains) ?? false
        if let request = pendingFocusDelivery,
           let requestedBundleID = spaceManager.allSpaces.lazy.flatMap(\.windows)
               .first(where: { $0.windowID == request.windowID })?.ownerBundleID,
           bundleID != requestedBundleID {
            pendingFocusDelivery = nil
            if focusRequest?.windowID == request.windowID { focusRequest = nil }
            diag.report("window_focus_delivery_cancelled", details: [
                "frontmostBundleID": bundleID ?? "none",
                "reason": "another_app_activated",
                "windowID": "\(request.windowID)",
            ])
        }
        guard let bundleID, !frontmostAppIsExcluded else { return }

        // NSWorkspace tells us which application is in front synchronously, before the bounded
        // AX query can tell us which of its windows is focused. That gap is user-visible: a quick
        // Command-Tab can read the previous MRU head even though the launcher already put the new
        // app on screen. Bundle identity is enough only when exactly one managed window for that
        // app is on a desktop currently showing; any wider choice remains the AX probe's job.
        //
        // The model's active desktop is only "showing" while macOS agrees. A fullscreen Space
        // leaves the model on the desktop shown before it, and crediting the app's window there
        // promoted a window the user never touched over the one they left (KHA-829).
        let topology = spaceSwitcher?.spaceTopology()
        let visibleMatches: [(spaceID: UUID, stackID: String, window: SpaceWindow)] =
            spaceManager.connectedSpaceStacks.flatMap { stack
                -> [(spaceID: UUID, stackID: String, window: SpaceWindow)] in
                guard let activeSpace = stack.spaces.first(where: { $0.id == stack.activeSpaceID })
                else { return [] }
                if let showing = topology?.stack(id: stack.id),
                   showing.currentDesktopIndex.flatMap({
                       spaceManager.spaceID(stackID: stack.id, at: $0)
                   }) != activeSpace.id {
                    return []
                }
                return activeSpace.windows.compactMap { window in
                    window.ownerBundleID == bundleID
                        ? (spaceID: activeSpace.id, stackID: stack.id, window: window)
                        : nil
                }
            }
        let candidateIDs = visibleMatches.map { "\($0.window.windowID)" }.joined(separator: ",")
        guard visibleMatches.count == 1, let match = visibleMatches.first else {
            diag.report("app_activation_attribution_skipped", details: [
                "bundleID": bundleID,
                "candidateCount": "\(visibleMatches.count)",
                "candidateWindowIDs": candidateIDs,
                "reason": visibleMatches.isEmpty ? "no_visible_window" : "ambiguous_visible_windows",
                "source": source.rawValue,
            ])
            return
        }
        guard spaceSwitcher?.isSwitchInFlight(stackID: match.stackID) != true else {
            diag.report("app_activation_attribution_skipped", details: [
                "bundleID": bundleID,
                "candidateCount": "1",
                "candidateWindowIDs": candidateIDs,
                "reason": "space_switch_in_flight",
                "source": source.rawValue,
            ])
            return
        }

        spaceManager.bringWindowToFront(
            windowID: match.window.windowID,
            inSpaceID: match.spaceID,
            activatedAt: clock()
        )
        diag.report("app_activation_attributed", details: [
            "bundleID": bundleID,
            "candidateCount": "1",
            "source": source.rawValue,
            "space": spaceLabel(forID: match.spaceID),
            "windowID": "\(match.window.windowID)",
            "order": windowOrderDescription(spaceID: match.spaceID),
        ])
        delegate?.spaceControllerDidMutateState(self)
    }

    public func markOverlayPresentation(
        _ phase: OverlayPresentationPhase,
        context: OverlayPresentationContext
    ) {
        overlayPresentationRecorder.mark(phase, for: context)
    }

    public func updateOverlayHostingView(
        _ state: OverlayHostingViewState,
        context: OverlayPresentationContext
    ) {
        overlayPresentationRecorder.updateHostingView(state, for: context)
    }

    public func completeOverlayPresentation(
        _ context: OverlayPresentationContext,
        outcome: OverlayPresentationOutcome
    ) {
        overlayPresentationRecorder.complete(context, outcome: outcome)
        if activeOverlayPresentation == context {
            activeOverlayPresentation = nil
        }
    }

    // MARK: - KeyboardEventDelegate

    public func handleKeyEvent(_ event: DebutKeyEvent) {
        handleKeyEvent(event, overlayPresentation: nil)
    }

    public func handleKeyEvent(
        _ event: DebutKeyEvent,
        overlayPresentation: OverlayPresentationContext?
    ) {
        if let overlayPresentation {
            activeOverlayPresentation = overlayPresentation
            overlayPresentationRecorder.updateConfiguredDelay(
                milliseconds: max(0, overlayPresentationDelay) * 1_000,
                for: overlayPresentation
            )
        }
        var keyEventDetails = ["keyEvent": "\(event)"]
        switch event {
        case .cmdTabTap, .cmdTabHold, .cmdShiftTabHold:
            keyEventDetails["frontmostBundleID"] = frontmostAppBundleID ?? "unknown"
            keyEventDetails["mruOrder"] = windowOrderDescription(
                spaceID: spaceManager.activeSpaceID
            )
        default:
            break
        }
        diag.report("key_event", level: .transient, details: keyEventDetails)

        switch event {
        case .moveFocusedWindowToAdjacentSpace, .cmdRelease:
            break
        default:
            followingWindowMove = nil
            if pendingSpaceFocus?.command == .moveFocusedWindow { pendingSpaceFocus = nil }
        }

        // Once system-owned confirmation UI takes over, the held keyboard session has no
        // visible selector to navigate. Only its release boundary remains meaningful: it
        // commits the transaction the user already staged without taking focus back.
        if isOverlaySessionYielded {
            if event == .cmdRelease { commitYieldedOverlaySession() }
            diag.refreshState()
            return
        }

        if isSpaceManagerVisible, activeTutorialScope != nil {
            switch event {
            case .quitSelectedApp, .closeSelectedWindow, .addDesktop, .removeDesktop,
                 .nextDisplayStack,
                 .switchAdjacentSpace, .switchToSpace, .switchToSpaceKeepingCurrentApplication,
                 .moveFocusedWindowToAdjacentSpace, .toggleApplication,
                 .moveWindowLeft, .moveWindowRight, .jumpToSpace, .jumpToLastSpace:
                return
            default: break
            }
        }
        if isSpaceManagerVisible, overlayMode == .altTab, Self.isStageOnly(event) {
            diag.report("alt_tab_ignored_stage_action", level: .transient, details: [
                "keyEvent": "\(event)",
            ])
            return
        }

        // Hover is tentative until the next overlay command. Promote it once here, before
        // dispatch, so every existing and future command reads the same selected indices. Escape
        // is deliberately excluded: abandoning the overlay must also abandon the hover.
        let keyboardTookOverlayOwnership = isSpaceManagerVisible
            && Self.takesOverlaySelectionOwnership(event)
        let overlayViewUpdateSequenceBeforeEvent = overlayViewUpdateSequence
        if isSpaceManagerVisible, event != .escape {
            promoteProvisionalPointerTarget()
            if keyboardTookOverlayOwnership {
                overlayKeyboardInteractionSequence += 1
            }
        }

        switch event {
        case .cmdTabTap:
            handleCmdTabTap()
        case .cmdTabHold:
            if isSpaceManagerVisible {
                cycleWindow(forward: true)
            } else {
                openOverlay(selectNextWindow: true)
            }
        case .cmdShiftTabHold:
            if isSpaceManagerVisible {
                cycleWindow(forward: false)
            } else {
                openOverlay(selectLastWindow: true)
            }
        case .cmdOptionTabHold:
            if isSpaceManagerVisible {
                cycleSpace(forward: true)
            } else {
                openOverlay(selectNextSpace: true)
            }
        case .cmdOptionShiftTabHold:
            if isSpaceManagerVisible {
                cycleSpace(forward: false)
            } else {
                openOverlay(selectPreviousSpace: true)
            }
        case .altTabHold:
            openOrCycleAltTab(forward: true)
        case .altTabShiftHold:
            openOrCycleAltTab(forward: false)
        case .altTabHoldRepeat:
            cycleAltTab(forward: true, wraps: false)
        case .altTabShiftHoldRepeat:
            cycleAltTab(forward: false, wraps: false)
        case .cmdRelease:
            commitSelection()
        case .escape:
            discardOverlay()
        case .lockOverlay:
            diag.report("overlay_locked")
        case .nextWindow:
            stepWindow(forward: true)
        case .nextWindowRepeat:
            stepWindow(forward: true, wraps: false)
        case .previousWindow:
            stepWindow(forward: false)
        case .previousWindowRepeat:
            stepWindow(forward: false, wraps: false)
        case .selectLeft:
            stepWindow(forward: false)
        case .selectDown:
            if overlayMode == .altTab {
                stepWindow(forward: true)
            } else {
                selectCardInAdjacentSpace(forward: true)
            }
        case .selectUp:
            if overlayMode == .altTab {
                stepWindow(forward: false)
            } else {
                selectCardInAdjacentSpace(forward: false)
            }
        case .selectRight:
            stepWindow(forward: true)
        case .nextSpace:
            cycleSpace(forward: true)
        case .previousSpace:
            cycleSpace(forward: false)
        case .nextDisplayStack:
            cycleDisplayStack()
        case .jumpToSpace(let index):
            jumpToSpace(index: index - 1)
        case .jumpToLastSpace:
            jumpToSpace(index: overlaySpaceManager.spaces.count - 1)
        case .switchAdjacentSpace(let offset):
            guard abs(offset) == 1, let switcher = spaceSwitcher else { break }
            // See `quickSwitchToSpace`: a forged swipe leaves a held window behind, macOS's own
            // shortcut carries it.
            if pointerButtonIsHeld() {
                _ = switcher.switchToAdjacentSpaceWithSystemShortcut(
                    offset: offset,
                    stackID: spaceManager.selectedSpaceStackID
                )
            } else {
                _ = switcher.switchToAdjacentSpace(
                    offset: offset,
                    stackID: spaceManager.selectedSpaceStackID
                )
            }
        case .moveFocusedWindowToAdjacentSpace(let offset):
            moveFocusedWindowToAdjacentSpace(offset: offset)
        case .toggleApplication(let id):
            toggleApplication(id: id)
        case .switchToSpace(let position):
            quickSwitchToSpace(index: position - 1, keepingCurrentApplication: false)
        case .switchToSpaceKeepingCurrentApplication(let position):
            quickSwitchToSpace(index: position - 1, keepingCurrentApplication: true)
        case .moveWindowUp:
            moveWindow(direction: .up)
        case .moveWindowDown:
            moveWindow(direction: .down)
        case .moveWindowLeft:
            moveWindowWithinSpace(offset: -1)
        case .moveWindowRight:
            moveWindowWithinSpace(offset: 1)
        case .quitSelectedApp:
            quitSelectedApp()
        case .closeSelectedWindow:
            closeSelectedWindow()
        case .addDesktop:
            stageNewDesktop(at: .afterSelection)
        case .removeDesktop:
            stageDesktopRemoval(spaceIndex: selectedSpaceIndex)
        }

        // A command can legitimately stop at an edge without otherwise changing the model. The
        // view still needs to hear that the keyboard consumed hover so a stationary pointer does
        // not keep drawing (or later restoring) the old pointer selection.
        if keyboardTookOverlayOwnership,
           overlayViewUpdateSequence == overlayViewUpdateSequenceBeforeEvent,
           isSpaceManagerVisible, !isStageStackCommitInFlight {
            notifyOverlayUpdated()
        }

        // `key_event` above is filed before the handler runs, so it carries the state the
        // keystroke was about to change. A held-Tab sequence reports nothing else, so without
        // this the block stays a keystroke behind until the next press publishes it.
        diag.refreshState()
    }

    // MARK: - Quick switch

    /// Keep the command's window and intended destination while Dock acknowledges its route.
    /// macOS can temporarily focus another process at an intermediate desktop; asking for focus
    /// again on each press would move that other window instead of continuing this traversal.
    private func moveFocusedWindowToAdjacentSpace(offset: Int) {
        guard abs(offset) == 1, !isStageStackCommitInFlight,
              activeTutorialScope == nil, let switcher = spaceSwitcher,
              switcher.canMoveWindows else { return }

        if followingWindowMove == nil {
            var focusedWindowID = probeFocusedWindow().windowID
            // The report is a cache, and it lags: behind the frontmost process, behind one of its
            // windows on another desktop, and behind a sibling on this one — a new window whose
            // admission is still pending, or a raise whose own report names the window it left
            // (KHA-837). Moving the report's window then moves one the user is not looking at,
            // so the visible WindowServer order for the process in front decides.
            // A front window Debut does not track yet, or none at all, refuses the move below
            // rather than falling back to the stale one.
            let frontmostPID = windowService.frontmostApplicationPID()
            if let frontmostPID {
                focusedWindowID = windowService.frontmostWindowID(ownerPID: frontmostPID)
            }
            // An ignored app's windows never join a stage, so its front window is resolved from
            // the window server alone (KHA-839).
            let request: FollowingWindowMove?
            if frontmostAppIsExcluded {
                request = frontmostPID.flatMap { ownerPID in focusedWindowID.flatMap {
                    ignoredWindowMove(windowID: $0, ownerPID: ownerPID, offset: offset,
                                      switcher: switcher)
                } }
            } else if let windowID = focusedWindowID {
                // A window on a fullscreen Space has no desktop location, so it refuses there.
                // A frame the size of the screen is no evidence: a zoomed window on a desktop
                // matches it too (KHA-874).
                request = trackedWindowMove(windowID: windowID, offset: offset, switcher: switcher)
            } else {
                request = nil
            }
            guard let request else { return }
            followingWindowMove = request
            if isSpaceManagerVisible {
                stageStackTransaction.discard()
                isSpaceManagerVisible = false
                (keyboardService as? EventTapKeyboardService)?.overlayVisible = false
                dismissOverlayPresentation()
            }
        }
        guard var request = followingWindowMove,
              let index = spaceManager.spaceIndex(id: request.destinationID),
              let destinationID = spaceManager.spaceID(stackID: request.stackID, at: index + offset)
        else { return }
        request.destinationID = destinationID
        followingWindowMove = request
        continueFollowingWindowMove()
    }

    private func trackedWindowMove(windowID: CGWindowID, offset: Int,
                                   switcher: any SpaceSwitching) -> FollowingWindowMove? {
        guard let sourceID = spaceManager.spaceContainingWindow(windowID: windowID),
              let stackID = spaceManager.spaceStackID(containingSpaceID: sourceID),
              let sourceIndex = spaceManager.spaceIndex(id: sourceID),
              let stack = switcher.spaceTopology().stack(id: stackID),
              stack.currentDesktopIndex == sourceIndex,
              let location = switcher.desktopLocation(forWindow: windowID),
              location.stackID == stackID, location.index == sourceIndex,
              let window = spaceManager.allSpaces.first(where: { $0.id == sourceID })?
                .windows.first(where: { $0.windowID == windowID }),
              !excludedBundleIDs.contains(window.ownerBundleID), let ownerPID = window.ownerPID,
              spaceManager.spaceID(stackID: stackID, at: sourceIndex + offset) != nil
        else { return nil }
        return .init(windowID: windowID, ownerPID: ownerPID, stackID: stackID,
                     destinationID: sourceID)
    }

    /// A window on a fullscreen Space, or on every desktop, has no single desktop location, so
    /// it refuses here the way a tracked fullscreen window does.
    private func ignoredWindowMove(windowID: CGWindowID, ownerPID: pid_t, offset: Int,
                                   switcher: any SpaceSwitching) -> FollowingWindowMove? {
        guard let location = switcher.desktopLocation(forWindow: windowID),
              switcher.spaceTopology().stack(id: location.stackID)?.currentDesktopIndex
                == location.index,
              let sourceID = spaceManager.spaceID(stackID: location.stackID, at: location.index),
              spaceManager.spaceID(stackID: location.stackID, at: location.index + offset) != nil
        else { return nil }
        return .init(windowID: windowID, ownerPID: ownerPID, stackID: location.stackID,
                     destinationID: sourceID, ignoredSourceID: sourceID)
    }

    private func isIntermediateWindowMoveStop(_ presentation: DesktopSwitchIndicatorPresentation) -> Bool {
        guard let request = followingWindowMove, request.stackID == presentation.stackID,
              let destinationIndex = spaceManager.spaceIndex(id: request.destinationID)
        else { return false }
        return destinationIndex + 1 != presentation.desktopPosition
    }

    /// How long a move chain waits after a desktop arrives before taking its next hop.
    ///
    /// The Dock posts the desktop-change notification before it accepts another swipe. A hop
    /// posted inside that gap is sometimes answered with a swipe the opposite way, leaving the
    /// screen on the desktop the chain just left (KHA-1095). In Tart, 50ms still failed 1 of 20
    /// chains; 100ms failed none.
    public static let defaultWindowMoveSettleDelay: TimeInterval = 0.1

    private var lastDesktopArrival: Date?
    private var windowMoveSettleScheduled = false

    /// Move and follow one adjacent desktop at a time. Moving the focused window past an
    /// unconfirmed swipe lets macOS change desktops out of sequence. Presses update the final
    /// destination immediately, but the next relocation waits for the preceding desktop event
    /// and for the Dock to settle after it.
    private func continueFollowingWindowMove() {
        guard var request = followingWindowMove, !request.relocating else { return }
        guard let switcher = spaceSwitcher,
              let sourceID = request.ignoredSourceID
                ?? spaceManager.spaceContainingWindow(windowID: request.windowID),
              let sourceIndex = spaceManager.spaceIndex(id: sourceID),
              let finalIndex = spaceManager.spaceIndex(id: request.destinationID),
              let stack = switcher.spaceTopology().stack(id: request.stackID)
        else {
            followingWindowMove = nil
            return
        }
        guard pendingSpaceFocus?.command != .moveFocusedWindow,
              pendingSystemAttentionFocus?.windowID != request.windowID,
              !switcher.isSwitchInFlight(stackID: request.stackID),
              stack.currentDesktopIndex == sourceIndex else { return }
        spaceManager.selectSpaceStack(id: request.stackID)
        if sourceID == request.destinationID {
            follow(request, to: request.destinationID, at: stack.location(at: finalIndex))
            followingWindowMove = nil
            return
        }
        // Only the next hop waits; focusing the window where it already is does not swipe.
        if let lastDesktopArrival {
            let wait = windowMoveSettleDelay - clock().timeIntervalSince(lastDesktopArrival)
            if wait > 0 {
                guard !windowMoveSettleScheduled else { return }
                windowMoveSettleScheduled = true
                DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
                    self?.windowMoveSettleScheduled = false
                    self?.continueFollowingWindowMove()
                }
                return
            }
        }
        let index = sourceIndex + (finalIndex > sourceIndex ? 1 : -1)
        guard let location = stack.location(at: index),
              let destinationID = spaceManager.spaceID(stackID: request.stackID, at: index) else {
            followingWindowMove = nil
            return
        }
        request.relocating = true
        followingWindowMove = request
        // Superseded focus must not front the window on an intermediate desktop.
        pendingSpaceFocus = nil
        if pendingFocusDelivery?.windowID == request.windowID { pendingFocusDelivery = nil }
        if pendingSystemAttentionFocus?.windowID == request.windowID {
            pendingSystemAttentionFocus = nil
        }
        let windowID = request.windowID
        let ownerPID = request.ownerPID
        let requestID = request.id
        let ignored = request.ignoredSourceID != nil
        // The move reports on confirmation, so this marks how long the settle wait held the hop.
        diag.report("focused_window_move_started", details: [
            "windowID": "\(windowID)", "toSpaceIndex": "\(index)",
            "sinceArrivalMilliseconds": lastDesktopArrival.map {
                String(format: "%.0f", clock().timeIntervalSince($0) * 1_000)
            } ?? "none",
        ])
        switcher.moveWindow(windowID: windowID, to: location) { [weak self] moved in
            let finish: @Sendable () -> Void = { [weak self] in
                guard let self else { return }
                let confirmedSourceID = ignored
                    ? sourceID : self.spaceManager.spaceContainingWindow(windowID: windowID)
                guard moved, let confirmedSourceID,
                      ignored || self.spaceManager.allSpaces.first(where: { $0.id == confirmedSourceID })?
                        .windows.contains(where: { $0.windowID == windowID && $0.ownerPID == ownerPID }) == true,
                      self.spaceManager.allSpaces.contains(where: { $0.id == destinationID }) else {
                    if self.followingWindowMove?.id == requestID { self.followingWindowMove = nil }
                    self.diag.report("window_move_failed", details: ["windowID": "\(windowID)"])
                    return
                }
                if !ignored {
                    // Reconciliation may already have credited the window server's move while
                    // this callback was waiting for the main queue. Accept that membership too.
                    self.spaceManager.moveWindow(windowID: windowID, fromSpaceID: confirmedSourceID,
                                                 toSpaceID: destinationID, at: 0)
                }
                self.diag.report("focused_window_moved", details: [
                    "windowID": "\(windowID)", "toSpaceIndex": "\(index)",
                    "ignored": "\(ignored)",
                ])
                if !ignored { self.delegate?.spaceControllerDidMutateState(self) }
                // Another command can cancel following while the bridge confirms a move.
                // Keep the confirmed assignment, but never resume its superseded desktop route.
                guard var current = self.followingWindowMove, current.id == requestID else { return }
                current.relocating = false
                if ignored { current.ignoredSourceID = destinationID }
                self.followingWindowMove = current
                self.follow(current, to: destinationID, at: location)
            }
            if Thread.isMainThread { finish() }
            else { DispatchQueue.main.async(execute: finish) }
        }
    }

    /// Shows the desktop a moved window has reached and focuses the window there. An ignored
    /// app's window has no stage membership for a space switch to raise, so it takes the
    /// route system-owned windows do.
    private func follow(_ request: FollowingWindowMove, to spaceID: UUID, at location: DesktopLocation?) {
        if request.ignoredSourceID == nil {
            performSpaceSwitch(id: spaceID, raiseWindowID: request.windowID,
                               command: .moveFocusedWindow, trigger: .windowMove)
        } else {
            routeSystemAttention(windowID: request.windowID, ownerPID: request.ownerPID,
                                 location: location)
        }
    }

    /// Immediately switch to the space at the given index (configured modifier + 1-9).
    /// Works whether or not the overlay is open; if open, it is dismissed first.
    private func quickSwitchToSpace(index: Int, keepingCurrentApplication: Bool) {
        guard !isStageStackCommitInFlight,
              spaceManager.spaces.indices.contains(index) else { return }

        // Space window order is MRU. Capture the active app before switching,
        // then prefer that app's most-recent window in the destination space.
        let activeBundleID = spaceManager.activeSpace.windows.first?.ownerBundleID
        let targetSpace = spaceManager.spaces[index]
        let matchingWindowID = keepingCurrentApplication
            ? activeBundleID.flatMap { bundleID in
                targetSpace.windows.first(where: { $0.ownerBundleID == bundleID })?.windowID
            }
            : nil

        if isSpaceManagerVisible {
            stageStackTransaction.discard()
            isSpaceManagerVisible = false
            if let tapService = keyboardService as? EventTapKeyboardService {
                tapService.overlayVisible = false
            }
            dismissOverlayPresentation()
        }

        // The Dock drops a forged swipe while a window is held by its title bar, but answers its
        // own Switch to Desktop N and carries the window along. Any held button takes that route:
        // a press held still on a title bar looks like any other press from outside the app, and
        // apps drag windows by regions Accessibility does not report. Keeping the current
        // application is otherwise the whole point of that chord, so it still focuses, except
        // during a hold, where focusing another window would pull the drag apart.
        let windowIsHeld = pointerButtonIsHeld()
        let needsFocus = keepingCurrentApplication || swipeRouteCrossesAnotherSpace(to: targetSpace.id)
        performSpaceSwitch(id: targetSpace.id, raiseWindowID: matchingWindowID,
                           focusesWindow: needsFocus && !windowIsHeld,
                           command: .general, trigger: .quickSwitch,
                           usesSystemSwitch: windowIsHeld)
        selectedSpaceIndex = index
        selectedWindowIndex = 0
    }

    /// macOS focuses the front window of every Space a swipe route crosses. A report that arrives
    /// after the route has moved on names a window that is no longer showing, and the desktop
    /// follows it back unless the destination has already been given focus of its own.
    private func swipeRouteCrossesAnotherSpace(to targetID: UUID) -> Bool {
        guard fasterDesktopSwitchingEnabled,
              let stackID = spaceManager.spaceStackID(containingSpaceID: targetID),
              let targetIndex = spaceManager.spaceIndex(id: targetID),
              let stack = spaceSwitcher?.spaceTopology().stack(id: stackID),
              let destination = stack.location(at: targetIndex)?.desktopID,
              let destinationPosition = stack.orderedSpaceIDs.firstIndex(of: destination),
              let currentPosition = stack.currentSpaceIndex
        else { return false }
        return abs(destinationPosition - currentPosition) > 1
    }

    // MARK: - Private

    private func windowOrderDescription(spaceID: UUID) -> String {
        guard let space = spaceManager.allSpaces.first(where: { $0.id == spaceID }) else {
            return ""
        }
        return space.windows.map { "\($0.windowID)" }.joined(separator: ",")
    }

    private func initialCommandTabIndex(in windows: [SpaceWindow]) -> Int {
        if frontmostAppIsExcluded { return 0 }
        guard activeTutorialScope == nil, let frontmostAppBundleID else { return 1 }
        return windows.first?.ownerBundleID == frontmostAppBundleID ? 1 : 0
    }

    private func handleCmdTabTap() {
        if retryUnconfirmedFocusDelivery(for: .commandTab) { return }
        if let scope = tutorialScope, let focused = probeFocusedWindow().windowID, scope.windowIDs.contains(focused) {
            openOverlay(selectNextWindow: true)
            commitSelection()
            return
        }
        let activeSpace = spaceManager.activeSpace
        let targetIndex = initialCommandTabIndex(in: activeSpace.windows)
        guard activeSpace.windows.indices.contains(targetIndex) else { return }
        focusWindow(
            activeSpace.windows[targetIndex].windowID,
            inSpaceID: activeSpace.id,
            command: .commandTab
        )
        delegate?.spaceControllerDidMutateState(self)
    }

    private func openOverlay(selectNextWindow: Bool) {
        setupOverlay()
        overlayFocusCommand = .commandTab
        overlayPractice = .workspace
        let windows = overlaySpaceManager.activeSpace.windows
        selectedWindowIndex = windows.count >= 2 ? initialCommandTabIndex(in: windows) : 0
    }

    private func openOverlay(selectLastWindow: Bool) {
        setupOverlay()
        overlayFocusCommand = .commandTab
        overlayPractice = .workspace
        let windowCount = overlaySpaceManager.activeSpace.windows.count
        selectedWindowIndex = windowCount > 0 ? windowCount - 1 : 0
    }

    private func openOverlay(selectNextSpace: Bool) {
        setupOverlay()
        overlayPractice = .workspace
        selectedWindowIndex = 0
        cycleSpace(forward: true)
    }

    private func openOverlay(selectPreviousSpace: Bool) {
        setupOverlay()
        overlayPractice = .workspace
        selectedWindowIndex = 0
        cycleSpace(forward: false)
    }

    // MARK: - Alt-tab switcher

    /// Actions that only mean something against a drawn stack of spaces.
    ///
    /// The flat switcher shows none, so stepping between them has nothing to point at while
    /// still moving the stage cursor the selector is mirrored onto — a later commit, quit or
    /// close would then act on a window other than the one on screen. A window move is worse
    /// than useless: it reassigns the window's desktop with nothing on screen to say where it
    /// went.
    private static func isStageOnly(_ event: DebutKeyEvent) -> Bool {
        switch event {
        case .nextSpace, .previousSpace, .nextDisplayStack,
             .jumpToSpace, .jumpToLastSpace,
             .moveWindowUp, .moveWindowDown, .moveWindowLeft, .moveWindowRight,
             .addDesktop, .removeDesktop:
            true
        default:
            false
        }
    }

    /// Keys that move the overlay cursor transfer selection ownership away from hover. Action
    /// keys still resolve their target through hover, but do not need a view update before their
    /// close, quit, commit, or dismissal lifecycle completes.
    private static func takesOverlaySelectionOwnership(_ event: DebutKeyEvent) -> Bool {
        switch event {
        case .cmdTabHold, .cmdShiftTabHold,
             .cmdOptionTabHold, .cmdOptionShiftTabHold,
             .altTabHold, .altTabShiftHold, .altTabHoldRepeat, .altTabShiftHoldRepeat,
             .nextWindow, .nextWindowRepeat, .previousWindow, .previousWindowRepeat,
             .selectLeft, .selectDown, .selectUp, .selectRight,
             .nextSpace, .previousSpace, .nextDisplayStack,
             .jumpToSpace, .jumpToLastSpace,
             .moveWindowUp, .moveWindowDown, .moveWindowLeft, .moveWindowRight:
            true
        default:
            false
        }
    }

    /// The session's window-stepping bindings — bare Tab and bare backtick — are matched with the
    /// held primary modifier stripped, so the flat switcher reaches them as Option+Tab and
    /// Option+backtick without either needing a global chord of its own. Both switchers show
    /// windows, so the step lands on whichever cursor is drawn.
    private func stepWindow(forward: Bool, wraps: Bool = true) {
        if isSpaceManagerVisible, overlayMode == .altTab {
            cycleAltTab(forward: forward, wraps: wraps)
        } else {
            cycleWindow(forward: forward, wraps: wraps)
        }
    }

    /// A scroll steps the drawn cursor the way a held arrow does: it takes the selection from
    /// hover, and stops at the ends rather than wrapping or crossing into another stage.
    public func stepWindowSelection(by steps: Int) {
        guard isSpaceManagerVisible, !isOverlaySessionYielded, steps != 0 else { return }
        let overlayViewUpdateSequenceBeforeScroll = overlayViewUpdateSequence
        promoteProvisionalPointerTarget()
        overlayKeyboardInteractionSequence += 1
        for _ in 0..<abs(steps) {
            stepWindow(forward: steps > 0, wraps: false)
        }
        // A scroll past the end moves nothing, but the view still has to drop the hover.
        if overlayViewUpdateSequence == overlayViewUpdateSequenceBeforeScroll,
           !isStageStackCommitInFlight {
            notifyOverlayUpdated()
        }
        diag.refreshState()
    }

    private func openOrCycleAltTab(forward: Bool) {
        // The stage session owns the held Cmd. Reusing its overlay for a second switcher would
        // leave the user holding a modifier that no longer commits what they are looking at.
        guard !isSpaceManagerVisible || overlayMode == .altTab else { return }
        if isSpaceManagerVisible {
            cycleAltTab(forward: forward)
        } else {
            openAltTab(forward: forward)
        }
    }

    private func openAltTab(forward: Bool) {
        setupOverlay(mode: .altTab)
        overlayPractice = .allWindows

        // Only a live read may reorder the MRU here. The cached focus is the last report already
        // applied to it, so re-promoting that could only undo fresher writes — a fast second
        // Option-Tab put the window being left back on top and landed on the current window.
        // Debut's own windows never produce a report, so their key window is read directly.
        if let ownWindowID = ownSwitcherKeyWindow()?.windowID,
           let ownSpaceID = spaceManager.spaceContainingWindow(windowID: ownWindowID) {
            spaceManager.bringWindowToFront(windowID: ownWindowID, inSpaceID: ownSpaceID)
            delegate?.spaceControllerDidMutateState(self)
        }
        altTabEntries = overlaySpaceManager.globalWindowOrder()

        // Entry 0 is the window the user is already on — they opened a switcher to leave it —
        // so a forward summon lands on the next one down the list.
        altTabSelectionIndex = if !forward {
            max(0, altTabEntries.count - 1)
        } else {
            altTabEntries.count >= 2 ? 1 : 0
        }
        syncStageSelection(toAltTabIndex: altTabSelectionIndex)
    }

    private func cycleAltTab(forward: Bool, wraps: Bool = true) {
        guard isSpaceManagerVisible, overlayMode == .altTab, !altTabEntries.isEmpty else { return }
        let count = altTabEntries.count
        let step = forward ? 1 : -1
        altTabSelectionIndex = wraps
            ? (altTabSelectionIndex + step + count) % count
            : min(count - 1, max(0, altTabSelectionIndex + step))
        syncStageSelection(toAltTabIndex: altTabSelectionIndex)
        notifyOverlayUpdated()
    }

    /// Keeps the stage cursor pointing at the same window as the alt-tab cursor, so commands
    /// that resolve a selection — quit, close, commit — need no notion of which switcher is up.
    private func syncStageSelection(toAltTabIndex index: Int) {
        guard let entry = altTabEntries[safe: index],
              let stackID = spaceManager.spaceStackID(containingSpaceID: entry.spaceID)
        else { return }
        // A space on another display is only addressable by `selectedSpaceIndex` once its stack
        // is the selected one; the stage overlay can never reach this, alt-tab routinely does.
        if stackID != spaceManager.selectedSpaceStackID {
            spaceManager.selectSpaceStack(id: stackID)
        }
        let preview = overlaySpaceManager
        guard let spaceIndex = preview.spaces.firstIndex(where: { $0.id == entry.spaceID }),
              let windowIndex = preview.spaces[spaceIndex].windows.firstIndex(where: {
                  $0.windowID == entry.window.windowID
              })
        else { return }
        selectedSpaceIndex = spaceIndex
        selectedWindowIndex = windowIndex
    }

    private func setupOverlay(mode: OverlayMode = .stages) {
        overlayPractice = nil
        tutorialMovedWindowIDs = []
        pendingPractice = nil
        overlayMode = mode
        overlayFocusCommand = .general
        provisionalPointerTarget = nil
        isOverlaySessionYielded = false
        let presentation = activeOverlayPresentation
        let focusedWindow = probeFocusedWindow()
        activeTutorialScope = tutorialScope.flatMap { scope in
            focusedWindow.windowID.map { scope.windowIDs.contains($0) } == true ? scope : nil
        }
        focusedWindowID = focusedWindow.windowID
        focusedWindowFrame = focusedWindow.frame
        focusedWindowIsFullscreen = focusedWindow.isFullscreen
        if let presentation {
            overlayPresentationRecorder.mark(.focusProbeCompleted, for: presentation)
        }
        if let presentation {
            overlayPresentationRecorder.mark(.controllerAccepted, for: presentation)
        }

        stageStackTransaction.discard()

        // Removing an inactive desktop need not change the Space currently showing, so there
        // may be no active-space notification. Recheck at the point where a stale space would
        // otherwise become visible; this is event-driven by the user's overlay command.
        reconcileSpacesWithCachedDesktops()

        isSpaceManagerVisible = true
        if let tapService = keyboardService as? EventTapKeyboardService {
            tapService.overlayVisible = true
        }
        if let index = spaceManager.spaces.firstIndex(where: { $0.id == spaceManager.activeSpaceID }) {
            selectedSpaceIndex = index
        }
        preOverlaySpaceID = spaceManager.activeSpaceID
        preOverlaySpaceStackID = spaceManager.selectedSpaceStackID
        let assignedWindowIDs = spaceManager.allSpaces.flatMap { $0.windows.map(\.windowID) }
        pruneWindowPreviews(assignedWindowIDs: Set(assignedWindowIDs))
        let cachedCount = variedWindowPreviewIDs.intersection(assignedWindowIDs).count
        let promoted = previewDebouncer.takePending().keys
        let stale = windowIDsNeedingCapture()
        pendingPreviewCaptureIDs = (stale + promoted.filter { !stale.contains($0) })
            .filter { activeTutorialScope?.windowIDs.contains($0) ?? true }
        startFrontWindowCapture(overlayPresentation: presentation)
        if let presentation {
            let workload = PerformanceWorkload(
                spaces: spaceManager.spaces.count,
                windows: assignedWindowIDs.count,
                captures: pendingPreviewCaptureIDs.count
            )
            overlayPresentationRecorder.updateEnvironment(
                for: presentation,
                previewCache: .classify(cached: cachedCount, assigned: assignedWindowIDs.count),
                workload: workload,
                cachedPreviewCount: cachedCount
            )
        }
        scheduleOverlayPresentation()
    }

    private func scheduleOverlayPresentation() {
        overlayPresentationGeneration &+= 1
        let generation = overlayPresentationGeneration

        let delay = max(0, overlayPresentationDelay)
        let releasesAtSchedule = keyboardService.releasesDelivered
        if let presentation = activeOverlayPresentation {
            overlayPresentationRecorder.mark(.presentationScheduled, for: presentation)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            // After a main-queue stall this deadline can run ahead of a release the tap already
            // queued, and revealing then flashes the overlay for a tap.
            guard let self,
                  self.overlayPresentationGeneration == generation,
                  self.isSpaceManagerVisible,
                  !self.isOverlayPresented,
                  self.keyboardService.releasesDelivered == releasesAtSchedule
            else { return }

            self.isOverlayPresented = true
            self.previewFreshness.sessionRevealed(
                cards: self.previewCardFreshness(),
                pendingCaptures: self.pendingPreviewCaptureIDs.count
            )
            let presentation = self.activeOverlayPresentation
            if let presentation {
                self.overlayPresentationRecorder.mark(.presentationDeadlineFired, for: presentation)
            }
            self.diag.report("overlay_opened")
            self.delegate?.spaceControllerDidOpenOverlay(
                self,
                overlayPresentation: presentation
            )
            // Capturing before this point puts SCK enumeration, capture completions and the
            // resulting view rebuilds on the main queue ahead of the overlay's first frame,
            // which measured as ~37ms of render-submission delay for a two-line block.
            self.captureDirtyWindowPreviews(overlayPresentation: presentation)
        }
    }

    private func dismissOverlayPresentation(
        beforePresentationOutcome: OverlayPresentationOutcome = .hiddenBeforeReveal,
        fades: Bool = false
    ) {
        overlayPresentationGeneration &+= 1
        guard isOverlayPresented else {
            if let presentation = activeOverlayPresentation {
                overlayPresentationRecorder.complete(
                    presentation,
                    outcome: beforePresentationOutcome
                )
                activeOverlayPresentation = nil
            }
            return
        }
        isOverlayPresented = false
        previewFreshness.sessionEnded()
        delegate?.spaceControllerDidCloseOverlay(
            self,
            overlayPresentation: activeOverlayPresentation,
            fades: fades
        )
    }

    private func notifyOverlayUpdated() {
        guard isOverlayPresented else { return }
        overlayViewUpdateSequence += 1
        delegate?.spaceControllerDidUpdateSelection(self)
    }

    /// Caps the blocking cross-process waits on the overlay-open path. An unresponsive app
    /// would otherwise stall the probe for the seconds-long system default; falling back to
    /// "not fullscreen" costs nothing.
    ///
    /// The bound has to be applied to each element the probe messages: it is scoped to the
    /// element ref it is set on, not to the app's connection.
    static let focusProbeTimeout: TimeInterval = 0.05

    private func probeFocusedWindow() -> FocusedWindowSnapshot {
        if let focusedWindowSnapshotProvider {
            return focusedWindowSnapshotProvider()
        }
        if let ownKeyWindow = ownSwitcherKeyWindow() { return ownKeyWindow }
        let windowID = focusedWindowID ?? spaceManager.activeSpace.windows.first?.windowID
        let frame = windowID.flatMap { windowFrames[$0] }
        return FocusedWindowSnapshot(
            windowID: windowID,
            frame: frame,
            isFullscreen: frame.map(Self.frameFillsScreen) ?? false
        )
    }

    /// Debut's own windows never produce a focus report: discovery drops this process's
    /// activations so the switcher is never named the app the user switched to. Settings is
    /// admitted as a switcher entry all the same, so while it is key the cached focus still names
    /// the window the user left for it. Reading AppKit's own key window is local and bounded, so
    /// this adds no AX or WindowServer round trip. Only a window the switchers offer counts; the
    /// overlay or onboarding being key says nothing about the user's place.
    private func ownSwitcherKeyWindow() -> FocusedWindowSnapshot? {
        guard let ownKeyWindow = ownKeyWindowProvider.map({ $0() }) ?? Self.localKeyWindowSnapshot(),
              let windowID = ownKeyWindow.windowID,
              tutorialScope?.windowIDs.contains(windowID) == true
                  || spaceManager.spaceContainingWindow(windowID: windowID) != nil
        else { return nil }
        return ownKeyWindow
    }

    private static func localKeyWindowSnapshot() -> FocusedWindowSnapshot? {
        MainActor.assumeIsolated {
            let application = NSApplication.shared
            guard application.isActive, let window = application.keyWindow else { return nil }
            let frame = window.frame
            let top = NSScreen.screens.first?.frame.maxY ?? frame.maxY
            return FocusedWindowSnapshot(
                windowID: CGWindowID(window.windowNumber),
                frame: CGRect(
                    x: frame.minX,
                    y: top - frame.maxY,
                    width: frame.width,
                    height: frame.height
                ),
                isFullscreen: false
            )
        }
    }

    private static func frameFillsScreen(_ frame: CGRect) -> Bool {
        NSScreen.screens.contains { screen in
            abs(frame.width - screen.frame.width) < 1 &&
                abs(frame.height - screen.frame.height) < 1
        }
    }

    /// A missing capture can mean that a window is merely hidden, so a preview is retained until
    /// its assignment is gone. Per AGENTS.md, absence from AX or CGWindowList never proves
    /// destruction.
    private func pruneWindowPreviews(assignedWindowIDs: Set<CGWindowID>) {
        windowPreviews = windowPreviews.filter { assignedWindowIDs.contains($0.key) }
        windowSizes = windowSizes.filter { assignedWindowIDs.contains($0.key) }
        windowFrames = windowFrames.filter { assignedWindowIDs.contains($0.key) }
        variedWindowPreviewIDs.formIntersection(assignedWindowIDs)
        previewCacheEntries = previewCacheEntries.filter { assignedWindowIDs.contains($0.key) }
    }

    /// The windows whose cached preview cannot be trusted for this activation. Everything else
    /// is served from `windowPreviews` without a capture.
    private func windowIDsNeedingCapture() -> [CGWindowID] {
        guard windowPreviewsEnabled else { return [] }
        let assignedWindows = spaceManager.allSpaces.flatMap(\.windows)
        guard previewRefreshPolicy == .lastActiveOnly else {
            return assignedWindows.map(\.windowID)
        }

        // The window in front of the active space is the one that was just being used, so its
        // content is the one most likely to have moved on since the last capture.
        let lastActiveWindowID = spaceManager.activeSpace.windows.first?.windowID
        return assignedWindows.compactMap { window in
            if window.windowID == lastActiveWindowID { return window.windowID }
            guard windowPreviews[window.windowID] != nil,
                  let entry = previewCacheEntries[window.windowID]
            else { return window.windowID }
            if entry.windowTitle != window.windowTitle { return window.windowID }
            // Captured for another size setting: too few pixels to draw sharp, or more than
            // the overlay will ever draw.
            if entry.captureBudget != previewCaptureBudget { return window.windowID }
            if entry.appearanceGeneration != appearanceGeneration { return window.windowID }
            // Resized since: the old picture would be drawn letterboxed in the new card shape.
            if entry.windowWasResized(to: windowSizes[window.windowID]) { return window.windowID }
            // Age alone is not evidence. Recapturing showing windows past the TTL here replaced
            // a card after the reveal in 178 of 216 captures and changed it visibly in 8
            // (KHA-1114), so a window that changes on its own — video, chat, dashboards — is
            // refreshed only when its desktop settles into view, focus leaves it, or it retitles.
            return nil
        }
    }

    /// Fills a cold preview cache without presenting the overlay. Startup calls this after live
    /// assignments have been reconciled, so the first visible presentation can use screenshots
    /// immediately instead of revealing application-icon placeholders while capture begins.
    func prewarmWindowPreviews() {
        guard !isSpaceManagerVisible else { return }
        let assignedWindowIDs = spaceManager.allSpaces.flatMap { $0.windows.map(\.windowID) }
        pruneWindowPreviews(assignedWindowIDs: Set(assignedWindowIDs))
        let missingWindowIDs = assignedWindowIDs.filter { windowPreviews[$0] == nil }
        captureWindowPreviews(
            windowIDs: missingWindowIDs,
            reason: "startup_prewarm"
        )
    }

    private func captureDirtyWindowPreviews(
        overlayPresentation: OverlayPresentationContext? = nil
    ) {
        let windowIDs = pendingPreviewCaptureIDs
        pendingPreviewCaptureIDs = []

        captureWindowPreviews(
            windowIDs: windowIDs,
            overlayPresentation: overlayPresentation,
            reason: "overlay_refresh"
        )
    }

    private func captureWindowPreviews(
        windowIDs: [CGWindowID],
        overlayPresentation: OverlayPresentationContext? = nil,
        reason: String,
        priority: PreviewCapturePriority? = nil
    ) {
        guard windowPreviewsEnabled else { return }
        guard !windowIDs.isEmpty else {
            _ = PreviewCaptureMetrics(
                windowIDs: [],
                overlayPresentation: overlayPresentation,
                overlayPresentationRecorder: overlayPresentationRecorder
            ).finish()
            diag.report("preview_capture_skipped", level: .transient, details: [
                "cached": "\(windowPreviews.count)",
                "reason": reason,
            ])
            return
        }
        if previewCaptureSuspended, priority == .background { return }
        if let overlayPresentation { pendingCaptureOverlayPresentation = overlayPresentation }
        previewCaptureScheduler.enqueue(windowIDs.map {
            PreviewCaptureRequest(
                windowID: $0,
                priority: priority ?? overlayCapturePriority(for: $0),
                reason: reason
            )
        })
    }

    /// The selected card first, then the stage the overlay is showing, then the rest.
    private func overlayCapturePriority(for windowID: CGWindowID) -> PreviewCapturePriority {
        guard isSpaceManagerVisible else { return .overlay }
        let space = overlaySpaceManager.spaces[safe: selectedSpaceIndex]
        if space?.windows[safe: selectedWindowIndex]?.windowID == windowID { return .selected }
        if space?.windows.contains(where: { $0.windowID == windowID }) == true { return .visible }
        return .overlay
    }

    private func runPreviewCaptureBatch(
        _ batch: [PreviewCaptureRequest],
        completion: @escaping () -> Void
    ) {
        let windowIDs = batch.map(\.windowID)
        let reason = batch.first?.reason ?? "unknown"
        let overlayPresentation = batch.contains { $0.priority != .background }
            ? pendingCaptureOverlayPresentation
            : nil
        if overlayPresentation != nil { pendingCaptureOverlayPresentation = nil }
        let generation = previewCaptureGeneration
        let metrics = PreviewCaptureMetrics(
            windowIDs: windowIDs,
            overlayPresentation: overlayPresentation,
            overlayPresentationRecorder: overlayPresentationRecorder
        )
        let clock = self.clock
        let captureBudget = previewCaptureBudget
        // A capture that started before a light/dark switch shows the old appearance.
        let appearanceGeneration = self.appearanceGeneration
        let windowSizes = self.windowSizes
        let windowOwnerPIDs = Self.ownerPIDs(of: windowIDs, in: spaceManager)
        let discarded = PreviewCaptureTally()
        let fellBack = PreviewCaptureTally()
        let timing = previewFreshness.batchStarted()
        // Only ever called back on the main queue, where the scheduler lives.
        let completion = MainQueueCompletion(run: completion)
        Task { [weak self, windowService] in
            await windowService.captureWindowImages(
                windowIDs: windowIDs,
                windowSizes: windowSizes,
                windowOwnerPIDs: windowOwnerPIDs,
                budget: captureBudget,
                onEnumerated: { matchedWindowIDs in
                    metrics.recordEnumeration(matchedWindowIDs: matchedWindowIDs)
                }
            ) { [weak self] capture in
                metrics.recordCapture(windowID: capture.windowID)
                if capture.fellBack { fellBack.increment() }
                // Luminance analysis draws the capture through Core Graphics. Doing it here
                // rather than in the main-queue hop keeps the render path free.
                let holdsContent = WindowImageStatistics.holdsContent(capture.image)
                // A non-nil image is not proof that ScreenCaptureKit returned window content.
                // Keep the last good bitmap and its original timestamp when validation fails,
                // so an expired entry remains visible and eligible for another refresh.
                //
                // alt-tab-macos rejects a bad capture the same way but gives up after three
                // retries, on the grounds that "a tile stuck forever on a stale thumbnail would
                // be worse than one that is briefly off" (`WindowThumbnails.acceptCapture`).
                // That holds for what they reject — a mid-restore-animation frame, which is
                // transient by construction and gone within ~0.6s. Debut's bad capture is a
                // window whose renderer has stopped producing frames because it is occluded or
                // on another desktop, which persists for as long as the user leaves it there, so
                // accepting after N retries would put the blank plate back. Keeping the stale
                // timestamp instead retries on every overlay open, unbounded, and resolves
                // itself the moment the window is on screen again.
                guard holdsContent else {
                    discarded.increment()
                    // Durable: discarding a capture the window server did return is the one
                    // outcome no other event records, so an unreported drop is unfalsifiable
                    // afterwards. A silent one hid every sparse window being thrown away
                    // behind a `preview_capture_completed` that looked like a clean run.
                    DiagnosticReporter.shared.report("preview_capture_discarded", details: [
                        "height": "\(capture.image.height)",
                        "reason": "no_content",
                        "width": "\(capture.image.width)",
                        "windowID": "\(capture.windowID)",
                    ])
                    return
                }
                let capturedAt = clock()
                DispatchQueue.main.async { [weak self] in
                    guard let self,
                          self.previewCaptureGeneration == generation,
                          let window = self.spaceManager.allSpaces
                              .flatMap(\.windows)
                              .first(where: { $0.windowID == capture.windowID })
                    else { return }

                    let previous = self.windowPreviews[capture.windowID]
                    self.windowPreviews[capture.windowID] = capture.image
                    if self.isOverlayPresented {
                        self.previewFreshness.previewDelivered(
                            windowID: capture.windowID,
                            previous: previous,
                            replacement: capture.image
                        )
                    }
                    self.previewCacheEntries[capture.windowID] = PreviewCacheEntry(
                        capturedAt: capturedAt,
                        windowTitle: window.windowTitle,
                        captureBudget: captureBudget,
                        windowSize: windowSizes[capture.windowID],
                        appearanceGeneration: appearanceGeneration
                    )
                    self.variedWindowPreviewIDs.insert(capture.windowID)
                    // The card observes its slot; only the state block needs telling.
                    self.diag.refreshState()
                }
            }
            let capturedCount = metrics.finish()
            let discardedCount = discarded.count
            let fellBackCount = fellBack.count
            DispatchQueue.main.async { [weak self] in
                self?.previewFreshness.batchFinished(
                    reason: reason,
                    windowIDs: windowIDs,
                    captured: capturedCount - discardedCount,
                    discarded: discardedCount,
                    fellBack: fellBackCount,
                    timing: timing
                )
                completion.run()
            }
            DiagnosticReporter.shared.report("preview_capture_completed", level: .transient, details: [
                "requested": "\(windowIDs.count)",
                "captured": "\(capturedCount)",
                "reason": reason,
            ])
        }
    }

    private static func ownerPIDs(
        of windowIDs: [CGWindowID],
        in spaceManager: SpaceManager
    ) -> [CGWindowID: pid_t] {
        let requested = Set(windowIDs)
        var owners: [CGWindowID: pid_t] = [:]
        for window in spaceManager.allSpaces.flatMap(\.windows) where requested.contains(window.windowID) {
            owners[window.windowID] = window.ownerPID
        }
        return owners
    }

    /// The window in use when the shortcut was pressed is the one card background capture can
    /// never have seen: focus has not left it. Its capture starts here rather than after the
    /// reveal, so it can land before the card is drawn. It no longer competes with the reveal
    /// for the main queue: held handles spare the enumeration, the capture runs off main, and a
    /// landing preview updates one card slot instead of rebuilding the overlay (KHA-1086).
    private func startFrontWindowCapture(overlayPresentation: OverlayPresentationContext?) {
        guard let frontWindowID = spaceManager.activeSpace.windows.first?.windowID,
              let index = pendingPreviewCaptureIDs.firstIndex(of: frontWindowID)
        else { return }
        pendingPreviewCaptureIDs.remove(at: index)
        captureWindowPreviews(
            windowIDs: [frontWindowID],
            overlayPresentation: overlayPresentation,
            reason: "overlay_front_window",
            priority: .selected
        )
    }

    // MARK: - Background capture (KHA-1084)

    /// Keeps a preview current between overlay opens. `settled` marks an event that is itself
    /// evidence the change is over — focus leaving the window, a desktop switch that finished —
    /// and captures at once. Anything else waits until the window has been quiet for
    /// `backgroundPreviewSettleDelay`.
    func capturePreviewInBackground(
        _ windowID: CGWindowID,
        reason: String,
        settled: Bool,
        atLeast minimumDelay: TimeInterval = 0
    ) {
        guard windowPreviewsEnabled, !previewCaptureSuspended,
              spaceOwningWindow(windowID: windowID) != nil
        else { return }
        if settled {
            previewDebouncer.cancel(windowID)
            captureWindowPreviews(windowIDs: [windowID], reason: reason, priority: .background)
        } else {
            previewDebouncer.debounce(windowID, reason: reason, atLeast: minimumDelay)
        }
    }

    /// Every window restyles on a light/dark switch. Previews keep showing until replaced; the
    /// windows on a showing desktop are recaptured once they have had a moment to redraw, which
    /// is what the settle delay gives them, and the rest at the next overlay open.
    public func systemAppearanceDidChange() {
        appearanceGeneration += 1
        diag.report("preview_appearance_invalidated", details: [
            "previews": "\(windowPreviews.count)",
        ])
        let showing = showingSpaceIDs.flatMap { spaceID in
            spaceManager.allSpaces.first { $0.id == spaceID }?.windows.map(\.windowID) ?? []
        }
        for windowID in showing {
            capturePreviewInBackground(windowID, reason: "appearance_changed", settled: false)
        }
    }

    /// A window's title can change every few seconds — one measured p50 5s, p10 1.6s — so the
    /// settle delay alone fired on nearly every change, and 94% of those captures were replaced
    /// before any overlay showed them (KHA-1111). Each window gets at most one title-driven
    /// capture per `titlePreviewCaptureInterval`, the trailing one, so its last state is still
    /// captured. The focused window gets none: focus leaving it captures it, and an overlay
    /// open captures the window in front.
    public func recordWindowTitleChange(windowID: CGWindowID) {
        guard windowID != focusedWindowID else { return }
        let sinceCapture = previewCacheEntries[windowID].map { clock().timeIntervalSince($0.capturedAt) }
        capturePreviewInBackground(
            windowID,
            reason: "title_changed",
            settled: false,
            atLeast: sinceCapture.map { titlePreviewCaptureInterval - $0 } ?? 0
        )
    }

    /// Windows discovery just found. Only one with no preview yet needs a first picture.
    public func recordWindowsAppeared(_ windowIDs: [CGWindowID]) {
        for windowID in windowIDs where windowPreviews[windowID] == nil {
            capturePreviewInBackground(windowID, reason: "window_appeared", settled: false)
        }
    }

    /// The notification fires once the switch has settled, so the windows now showing are
    /// drawn and may have changed while they were away. A route still crossing intermediate
    /// desktops has not arrived anywhere yet.
    ///
    /// Only a window away longer than the preview TTL is captured. Switching back and forth
    /// recaptured every window at each arrival, up to 72 between two reveals, though most had
    /// been captured seconds before on the previous visit (KHA-1112). One whose title, shape or
    /// appearance changed meanwhile is still recaptured at the next overlay open.
    private func captureShowingDesktopsInBackground() {
        guard !isSpaceManagerVisible,
              spaceSwitcher?.isSwitchInFlight(stackID: spaceManager.selectedSpaceStackID) != true
        else { return }
        previewFreshness.recordDesktopArrival()
        let now = clock()
        let windowIDs = showingSpaceIDs.flatMap { spaceID in
            spaceManager.allSpaces.first { $0.id == spaceID }?.windows.map(\.windowID) ?? []
        }.filter { windowID in
            guard windowPreviews[windowID] != nil, let entry = previewCacheEntries[windowID] else { return true }
            return now.timeIntervalSince(entry.capturedAt) >= previewCacheTTL
        }
        for windowID in windowIDs {
            capturePreviewInBackground(windowID, reason: "desktop_settled", settled: true)
        }
    }

    /// The desktop each connected display is showing, from the model: no window-server query.
    private var showingSpaceIDs: Set<UUID> {
        Set(spaceManager.connectedSpaceStacks.map(\.activeSpaceID))
    }

    /// Debut's blank captures come from windows that are not on screen, so debounced captures
    /// only fire for windows on a showing desktop. A window focus just left is the exception:
    /// its last frame is what the user saw, and a blank one is discarded.
    private func isOnShowingDesktop(_ windowID: CGWindowID) -> Bool {
        guard let spaceID = spaceOwningWindow(windowID: windowID) else { return false }
        return showingSpaceIDs.contains(spaceID)
    }

    /// What each card the overlay is about to reveal will show, for `preview_freshness`.
    private func previewCardFreshness() -> [PreviewCardFreshness] {
        let now = clock()
        return spaceManager.allSpaces.flatMap(\.windows)
            .filter { activeTutorialScope?.windowIDs.contains($0.windowID) ?? true }
            .map { window in
                let preview = windowPreviews[window.windowID]
                let age = preview == nil ? nil : previewCacheEntries[window.windowID]
                    .map { max(0, now.timeIntervalSince($0.capturedAt)) }
                return PreviewCardFreshness(
                    windowID: window.windowID,
                    ageSeconds: age,
                    shapeMismatch: preview.map {
                        Self.previewShapeDiffers($0, from: windowSizes[window.windowID])
                    } ?? false
                )
            }
    }

    /// Captures land a pixel or two off the window's shape, so only a difference a letterbox
    /// would show counts.
    static func previewShapeDiffers(_ preview: CGImage, from size: CGSize?) -> Bool {
        guard let size, size.width > 0, size.height > 0, preview.width > 0, preview.height > 0
        else { return false }
        let previewAspect = CGFloat(preview.width) / CGFloat(preview.height)
        return abs(previewAspect / (size.width / size.height) - 1) > 0.03
    }

    private func commitSelection() {
        guard isSpaceManagerVisible, !isStageStackCommitInFlight else { return }
        provisionalPointerTarget = nil
        isStageStackCommitInFlight = true
        // Adding and removing desktops renumbers the stages, so the selection is carried across
        // the commit by identity and found again afterwards.
        let changesDesktops = stageStackTransaction.changesDesktops
        let preview = overlaySpaceManager
        let selectedSpaceID = preview.spaces[safe: selectedSpaceIndex]?.id
        let selectedWindowID = preview.spaces[safe: selectedSpaceIndex]?
            .windows[safe: selectedWindowIndex]?.windowID
        commitStagedSession { [weak self] in
            guard let self else { return }
            if changesDesktops {
                self.reselect(spaceID: selectedSpaceID, windowID: selectedWindowID)
            }
            self.finishSelectionCommit()
        }
    }

    private func reselect(spaceID: UUID?, windowID: CGWindowID?) {
        let resolvedID = spaceID.map { committedDesktopIDs[$0] ?? $0 }
        let spaces = spaceManager.spaces
        selectedSpaceIndex = spaces.firstIndex { $0.id == resolvedID }
            ?? spaces.firstIndex { $0.id == spaceManager.activeSpaceID } ?? 0
        selectedWindowIndex = windowID.flatMap { windowID in
            spaces[safe: selectedSpaceIndex]?.windows.firstIndex { $0.windowID == windowID }
        } ?? 0
    }

    private func commitYieldedOverlaySession() {
        guard isOverlaySessionYielded, !isStageStackCommitInFlight else { return }
        provisionalPointerTarget = nil
        isStageStackCommitInFlight = true
        commitStagedSession { [weak self] in
            guard let self else { return }
            self.isStageStackCommitInFlight = false
            self.isOverlaySessionYielded = false
            self.activeTutorialScope = nil
            self.diag.report("overlay_yielded_transaction_committed")
        }
    }

    private func finishSelectionCommit() {
        guard isSpaceManagerVisible, isStageStackCommitInFlight else { return }
        defer { activeTutorialScope = nil }
        isStageStackCommitInFlight = false
        isSpaceManagerVisible = false
        if let tapService = keyboardService as? EventTapKeyboardService {
            tapService.overlayVisible = false
        }

        dismissOverlayPresentation(beforePresentationOutcome: .releasedBeforePresentation,
                                   fades: true)

        guard spaceManager.spaces.indices.contains(selectedSpaceIndex) else { return }
        let targetSpace = spaceManager.spaces[selectedSpaceIndex]
        let visibleTargetSpace = overlaySpaceManager.spaces[safe: selectedSpaceIndex]
        let raiseWindowID = visibleTargetSpace?.windows[safe: selectedWindowIndex]?.windowID

        if let raiseWindowID, let overlayPractice {
            let practice: OnboardingPractice
            if tutorialMovedWindowIDs.contains(raiseWindowID) { practice = .moveWindow }
            else if overlayPractice == .allWindows { practice = .allWindows }
            else if targetSpace.id != spaceManager.activeSpaceID { practice = .desktop }
            else { practice = .workspace }
            pendingPractice = (raiseWindowID, practice)
        }
        if activeTutorialScope != nil && raiseWindowID == nil { return }
        let focusCommand = overlayFocusCommand
        overlayFocusCommand = .general
        if let health = DevelopmentHealthRecorder.shared, let raiseWindowID {
            let showing = Set(spaceManager.connectedSpaceStacks.map(\.activeSpaceID))
            health.overlayCommitted(
                windowID: raiseWindowID,
                crossesDesktop: !showing.contains(targetSpace.id)
            )
        }
        let orderBeforeCommit = DevelopmentMeasurements.isEnabled
            ? windowOrderDescription(spaceID: targetSpace.id) : nil
        performSpaceSwitch(
            id: targetSpace.id,
            raiseWindowID: raiseWindowID,
            command: focusCommand,
            trigger: .overlay
        )

        var committedDetails = [
            "spaceIndex": "\(selectedSpaceIndex)",
            "windowIndex": "\(selectedWindowIndex)",
            "targetSpace": spaceLabel(forID: targetSpace.id),
            "windowID": raiseWindowID.map(String.init) ?? "none",
        ]
        if let orderBeforeCommit { committedDetails["orderBeforeCommit"] = orderBeforeCommit }
        diag.report("overlay_committed", details: committedDetails)
    }

    /// Keep the pointer's highlight apart from the keyboard cursor until a command consumes it.
    public func updateOverlayPointerSelection(spaceIndex: Int?, windowIndex: Int?) {
        let preview = overlaySpaceManager
        guard isSpaceManagerVisible, !isStageStackCommitInFlight, overlayMode == .stages
        else { return }
        guard let spaceIndex, let windowIndex else {
            provisionalPointerTarget = nil
            return
        }
        guard preview.spaces.indices.contains(spaceIndex),
              preview.spaces[spaceIndex].windows.indices.contains(windowIndex)
        else {
            provisionalPointerTarget = nil
            return
        }

        provisionalPointerTarget = OverlayTarget(
            spaceID: preview.spaces[spaceIndex].id,
            windowID: preview.spaces[spaceIndex].windows[windowIndex].windowID
        )
    }

    /// Feed flat-list hover into the same provisional target model as the stage overlay.
    public func updateAltTabPointerSelection(index: Int?) {
        guard isSpaceManagerVisible, !isStageStackCommitInFlight, overlayMode == .altTab
        else { return }
        guard let index else {
            provisionalPointerTarget = nil
            return
        }
        guard let entry = altTabEntries[safe: index] else {
            provisionalPointerTarget = nil
            return
        }

        provisionalPointerTarget = OverlayTarget(
            spaceID: entry.spaceID,
            windowID: entry.window.windowID
        )
    }

    /// Resolve the provisional stable identity against the latest preview, then make it the
    /// ordinary keyboard selection. Command handlers therefore need no pointer-specific branch.
    private func promoteProvisionalPointerTarget() {
        guard let target = provisionalPointerTarget else { return }
        provisionalPointerTarget = nil

        if overlayMode == .altTab {
            guard let index = altTabEntries.firstIndex(where: {
                $0.spaceID == target.spaceID && $0.window.windowID == target.windowID
            }) else { return }
            altTabSelectionIndex = index
            syncStageSelection(toAltTabIndex: index)
            return
        }

        let preview = overlaySpaceManager
        guard let spaceIndex = preview.spaces.firstIndex(where: { $0.id == target.spaceID }),
              let windowIndex = preview.spaces[spaceIndex].windows.firstIndex(where: {
                  $0.windowID == target.windowID
              })
        else { return }

        selectedSpaceIndex = spaceIndex
        selectedWindowIndex = windowIndex
    }

    /// Commit a window chosen with the pointer without waiting for Command release.
    public func commitOverlaySelection(spaceIndex: Int, windowIndex: Int) {
        let preview = overlaySpaceManager
        guard isSpaceManagerVisible, !isStageStackCommitInFlight,
              preview.spaces.indices.contains(spaceIndex),
              preview.spaces[spaceIndex].windows.indices.contains(windowIndex)
        else { return }

        selectedSpaceIndex = spaceIndex
        selectedWindowIndex = windowIndex
        provisionalPointerTarget = nil
        commitSelection()
    }

    /// Commit a card from the flat all-windows list. The flat index is resolved back into the
    /// stage cursor first so the existing cross-space and cross-display commit path stays the
    /// single source of truth for activation.
    public func commitAltTabSelection(index: Int) {
        guard isSpaceManagerVisible, overlayMode == .altTab,
              altTabEntries.indices.contains(index)
        else { return }

        altTabSelectionIndex = index
        syncStageSelection(toAltTabIndex: index)
        commitSelection()
    }

    /// A click on the blank backdrop cancels the switcher the way Escape does. It must not
    /// change what is shown: this used to hide every other application (KHA-780). The tutorial
    /// keeps its overlay, as before, since a stray click should not abandon a practice step.
    public func dismissOverlayFromPointer() {
        guard activeTutorialScope == nil,
              isSpaceManagerVisible,
              !isStageStackCommitInFlight
        else { return }
        discardOverlay()
        diag.report("overlay_dismissed_by_pointer")
    }

    @discardableResult
    public func moveWindowByDrag(
        windowID: CGWindowID,
        fromSpaceIndex: Int,
        toSpaceIndex: Int,
        toWindowIndex: Int
    ) -> Bool {
        let preview = overlaySpaceManager
        guard isSpaceManagerVisible, !isStageStackCommitInFlight,
              preview.spaces.indices.contains(fromSpaceIndex),
              preview.spaces.indices.contains(toSpaceIndex),
              canRelocate(from: fromSpaceIndex, to: toSpaceIndex),
              let window = preview.spaces[fromSpaceIndex].windows.first(where: {
                  $0.windowID == windowID
              }),
              fromSpaceIndex == toSpaceIndex ||
                  !TransientWindowIdentity.isTransient(window.ownerBundleID)
        else { return false }

        if let scope = activeTutorialScope {
            guard scope.practice == .moveWindow, windowID == scope.target.windowID,
                  scope.desktopIndices.contains(toSpaceIndex) else { return false }
        }
        let fromSpaceID = preview.spaces[fromSpaceIndex].id
        let toSpaceID = preview.spaces[toSpaceIndex].id
        stageStackTransaction.spaceMove(
            windowID: windowID,
            fromSpaceID: fromSpaceID,
            toSpaceID: toSpaceID,
            windowIndex: toWindowIndex,
            source: .pointer
        )

        if selectedSpaceIndex == toSpaceIndex,
           let movedIndex = overlaySpaceManager.spaces[toSpaceIndex].windows.firstIndex(where: {
               $0.windowID == windowID
           }) {
            selectedWindowIndex = movedIndex
        }

        notifyOverlayUpdated()
        return true
    }

    /// Stages a compact-overlay drop (KHA-553) after checking that the preview it was aimed at
    /// is still the one on screen. The drop names its gap by identity and is replayed that way,
    /// and it records an insertion only: it never promotes the window to the head of its stage.
    func moveWindowByPointerDrop(_ request: PointerWindowDropRequest) -> PointerWindowDropResult {
        guard isSpaceManagerVisible else { return .rejected("overlay hidden") }
        guard !isStageStackCommitInFlight else { return .rejected("commit in flight") }
        guard StageStructureFingerprint(spaces: overlaySpaceManager.spaces) == request.fingerprint
        else {
            return .rejected("stage structure changed")
        }
        guard request.createsDesktop else { return stagePointerDrop(request) }
        // The new desktop is staged first so the move has somewhere to land, and taken back out
        // if the move is refused: a drop that does nothing must not leave an empty desktop.
        guard activeTutorialScope == nil, canManageDesktops,
              let stackID = spaceManager.selectedSpaceStack?.id,
              let position = request.newDesktopPosition,
              !overlaySpaceManager.allSpaces.contains(where: { $0.id == request.toSpaceID })
        else { return .rejected("desktop management unavailable") }
        let selectedID = overlaySpaceManager.spaces[safe: selectedSpaceIndex]?.id
        stageStackTransaction.addDesktop(
            spaceID: request.toSpaceID,
            onStack: stackID,
            after: position == .top ? nil : overlaySpaceManager.spaces.last?.id
        )
        selectedSpaceIndex = overlaySpaceManager.spaces.firstIndex { $0.id == selectedID } ?? 0
        let result = stagePointerDrop(request)
        if result != .accepted {
            stageStackTransaction.removeDesktop(
                spaceID: request.toSpaceID,
                into: spaceManager.activeSpaceID
            )
        } else {
            diag.report("desktop_add_staged", details: ["source": "drop"])
        }
        return result
    }

    private func stagePointerDrop(_ request: PointerWindowDropRequest) -> PointerWindowDropResult {
        let preview = overlaySpaceManager
        guard let fromSpaceIndex = preview.spaces.firstIndex(where: { $0.id == request.fromSpaceID }),
              let toSpaceIndex = preview.spaces.firstIndex(where: { $0.id == request.toSpaceID })
        else { return .rejected("space unavailable") }
        guard let window = preview.spaces[fromSpaceIndex].windows.first(where: {
            $0.windowID == request.windowID
        }), window.id == request.modelID
        else { return .rejected("window identity changed") }
        guard canRelocate(from: fromSpaceIndex, to: toSpaceIndex) else {
            return .rejected("window moves unavailable")
        }
        guard fromSpaceIndex == toSpaceIndex
            || !TransientWindowIdentity.isTransient(window.ownerBundleID)
        else { return .rejected("transient window") }
        if let scope = activeTutorialScope {
            guard scope.practice == .moveWindow, request.windowID == scope.target.windowID,
                  scope.desktopIndices.contains(toSpaceIndex)
            else { return .rejected("tutorial scope") }
        }

        let remaining = preview.spaces[toSpaceIndex].windows.map(\.windowID)
            .filter { $0 != request.windowID }
        guard let index = request.placement.resolvedIndex(in: remaining) else {
            return .rejected("placement unavailable")
        }
        if fromSpaceIndex == toSpaceIndex,
           preview.spaces[fromSpaceIndex].windows.firstIndex(where: {
               $0.windowID == request.windowID
           }) == index {
            return .noChange
        }

        stageStackTransaction.pointerMove(
            windowID: request.windowID,
            fromSpaceID: request.fromSpaceID,
            toSpaceID: request.toSpaceID,
            placement: request.placement
        )
        if selectedSpaceIndex == toSpaceIndex,
           let movedIndex = overlaySpaceManager.spaces[toSpaceIndex].windows.firstIndex(where: {
               $0.windowID == request.windowID
           }) {
            selectedWindowIndex = movedIndex
        }
        notifyOverlayUpdated()
        return .accepted
    }

    // MARK: - Staged desktops

    /// Whether the overlay may offer to add or remove desktops right now.
    public var canStageDesktopChanges: Bool {
        isSpaceManagerVisible && !isStageStackCommitInFlight && overlayMode == .stages
            && activeTutorialScope == nil && canManageDesktops
    }

    /// Stages a desktop on the selected display: after the selected desktop, selecting it, or at
    /// the top or bottom of the stack, leaving the selection where it was. Nothing reaches macOS
    /// until the session commits, so Escape leaves no desktop behind.
    @discardableResult
    public func stageNewDesktop(at position: NewDesktopPosition = .afterSelection) -> UUID? {
        let preview = overlaySpaceManager
        guard canStageDesktopChanges, let stackID = spaceManager.selectedSpaceStack?.id else {
            diag.report("desktop_add_refused", level: .transient, details: ["reason": "unavailable"])
            return nil
        }
        let predecessorID: UUID? = switch position {
        case .afterSelection: preview.spaces[safe: selectedSpaceIndex]?.id ?? preview.spaces.last?.id
        case .top: nil
        case .bottom: preview.spaces.last?.id
        }
        let spaceID = UUID()
        let selectedID = position == .afterSelection ? spaceID : preview.spaces[safe: selectedSpaceIndex]?.id
        stageStackTransaction.addDesktop(spaceID: spaceID, onStack: stackID, after: predecessorID)
        selectedSpaceIndex = overlaySpaceManager.spaces.firstIndex { $0.id == selectedID } ?? 0
        if position == .afterSelection { selectedWindowIndex = 0 }
        diag.report("desktop_add_staged", details: [
            "source": position == .afterSelection ? "command" : "button",
            "position": "\(overlaySpaceManager.spaces.firstIndex { $0.id == spaceID } ?? -1)",
        ])
        notifyOverlayUpdated()
        return spaceID
    }

    /// Stages the removal of a desktop, its windows joining `destinationIndex`. With none named
    /// they join the desktop showing, which is where macOS itself would put them, or, when the
    /// showing desktop is the one going, its neighbour above, else below. The commit switches
    /// to the selection before a removed showing desktop is destroyed. A display's last
    /// desktop is refused.
    @discardableResult
    public func stageDesktopRemoval(spaceIndex: Int, into destinationIndex: Int? = nil) -> Bool {
        stageDesktopRemoval(spaceIndex: spaceIndex, into: destinationIndex, placement: nil)
    }

    private func stageDesktopRemoval(spaceIndex: Int, into destinationIndex: Int?,
                                     placement: PointerPlacement?) -> Bool {
        let preview = overlaySpaceManager
        let showingID = preview.activeSpaceID
        let neighbourID = preview.spaces[safe: spaceIndex - 1]?.id ?? preview.spaces[safe: spaceIndex + 1]?.id
        guard canStageDesktopChanges,
              preview.spaces.count > 1,
              let space = preview.spaces[safe: spaceIndex],
              let destinationID = destinationIndex.map({ preview.spaces[safe: $0]?.id })
                ?? (space.id == showingID ? neighbourID : showingID),
              destinationID != space.id,
              preview.spaces.contains(where: { $0.id == destinationID })
        else {
            diag.report("desktop_remove_refused", level: .transient, details: [
                "spaceIndex": "\(spaceIndex)",
                "reason": "unavailable",
            ])
            return false
        }
        let selectedID = preview.spaces[safe: selectedSpaceIndex]?.id
        stageStackTransaction.removeDesktop(spaceID: space.id, into: destinationID,
                                            placement: placement)

        let after = overlaySpaceManager.spaces
        if selectedID == space.id {
            selectedSpaceIndex = after.firstIndex { $0.id == destinationID } ?? 0
            selectedWindowIndex = 0
        } else if let selectedID, let index = after.firstIndex(where: { $0.id == selectedID }) {
            selectedSpaceIndex = index
        }
        diag.report("desktop_remove_staged", details: [
            "space": spaceLabel(forID: space.id),
            "into": spaceLabel(forID: destinationID),
            "source": destinationIndex == nil ? "command" : "merge",
        ])
        notifyOverlayUpdated()
        return true
    }

    /// A held plate dropped into another plate's gap, or between plates. Validated against the
    /// preview the overlay aimed at, like a window drop.
    func stagePlateDrop(_ request: PlateDropRequest) -> PointerWindowDropResult {
        let preview = overlaySpaceManager
        guard canStageDesktopChanges else { return .rejected("desktop management unavailable") }
        guard StageStructureFingerprint(spaces: preview.spaces) == request.fingerprint else {
            return .rejected("stage structure changed")
        }
        guard let sourceIndex = preview.spaces.firstIndex(where: { $0.id == request.spaceID }) else {
            return .rejected("space unavailable")
        }
        switch request.action {
        case let .merge(destinationID, placement):
            guard let destinationIndex = preview.spaces.firstIndex(where: { $0.id == destinationID })
            else { return .rejected("space unavailable") }
            return stageDesktopRemoval(spaceIndex: sourceIndex, into: destinationIndex,
                                       placement: placement) ? .accepted : .rejected("merge refused")
        case let .reorder(predecessorID):
            return stageDesktopReorder(spaceIndex: sourceIndex, after: predecessorID)
        }
    }

    /// Stages moving a desktop straight after another, or to the top. The selection follows
    /// its desktop by identity.
    private func stageDesktopReorder(spaceIndex: Int, after predecessorID: UUID?) -> PointerWindowDropResult {
        let preview = overlaySpaceManager
        guard let space = preview.spaces[safe: spaceIndex],
              let stackID = spaceManager.selectedSpaceStack?.id
        else { return .rejected("space unavailable") }
        let currentPredecessor = preview.spaces[safe: spaceIndex - 1]?.id
        guard predecessorID != currentPredecessor, predecessorID != space.id else { return .noChange }
        let selectedID = preview.spaces[safe: selectedSpaceIndex]?.id
        stageStackTransaction.reorderDesktop(spaceID: space.id, onStack: stackID, after: predecessorID)
        if let selectedID,
           let index = overlaySpaceManager.spaces.firstIndex(where: { $0.id == selectedID }) {
            selectedSpaceIndex = index
        }
        diag.report("desktop_reorder_staged", details: [
            "space": spaceLabel(forID: space.id),
            "to": "\(overlaySpaceManager.spaces.firstIndex { $0.id == space.id } ?? -1)",
        ])
        notifyOverlayUpdated()
        return .accepted
    }

    /// Carries out the desktops a session added and moved, one after another in the order they
    /// were staged, each straight after the desktop it was staged after. A created desktop's
    /// real space is swapped in for the id it was staged under; one macOS refuses is dropped
    /// with the edits aimed at it, so its windows stay where they were.
    private func applyStagedDesktopEdits(completion: @escaping @Sendable () -> Void) {
        switch stageStackTransaction.nextDesktopEdit {
        case nil:
            completion()
        case let .add(staged):
            let placement = desktopPlacement(after: staged.predecessorID, onStack: staged.stackID)
            addDesktop(onStack: staged.stackID, placement: placement) { [weak self] spaceID in
                guard let self else { return }
                self.stageStackTransaction.resolveDesktop(staged.spaceID, as: spaceID)
                if let spaceID { self.committedDesktopIDs[staged.spaceID] = spaceID }
                self.applyStagedDesktopEdits(completion: completion)
            }
        case let .reorder(reorder):
            let placement = desktopPlacement(after: reorder.predecessorID, onStack: reorder.stackID)
            reorderDesktop(spaceID: reorder.spaceID, placement: placement) { [weak self] in
                guard let self else { return }
                self.stageStackTransaction.finishReorder(reorder)
                self.applyStagedDesktopEdits(completion: completion)
            }
        }
    }

    /// Moves the desktop behind a space and reconciles, so the model takes macOS's new order.
    private func reorderDesktop(spaceID: UUID, placement: DesktopPlacement,
                                completion: @escaping @Sendable () -> Void) {
        guard let switcher = spaceSwitcher,
              let stackID = spaceManager.spaceStackID(containingSpaceID: spaceID),
              let index = spaceManager.spaceStacks.first(where: { $0.id == stackID })?
                .spaces.firstIndex(where: { $0.id == spaceID }),
              let location = switcher.spaceTopology().stack(id: stackID)?.location(at: index)
        else {
            diag.report("desktop_reorder_refused", details: ["space": spaceLabel(forID: spaceID)])
            completion()
            return
        }
        switcher.moveDesktop(location, placement: placement) { [weak self] moved in
            let controller = self
            let finish: @Sendable () -> Void = {
                guard let controller else { return completion() }
                controller.reconcileSpacesWithDesktops()
                controller.diag.report("desktop_reordered", details: [
                    "space": controller.spaceLabel(forID: spaceID),
                    "from": "\(location.index)",
                    "to": moved.map { "\($0.index)" } ?? "none",
                ])
                completion()
            }
            if Thread.isMainThread { finish() } else { DispatchQueue.main.async(execute: finish) }
        }
    }

    /// The macOS placement for a desktop staged after `predecessorID`. A predecessor that is
    /// not a desktop yet cannot be named to the window server, so the desktop goes last.
    private func desktopPlacement(after predecessorID: UUID?, onStack stackID: String) -> DesktopPlacement {
        guard let predecessorID else { return .start }
        guard let stack = spaceManager.spaceStacks.first(where: { $0.id == stackID }),
              let index = stack.spaces.firstIndex(where: { $0.id == predecessorID }),
              let desktopID = spaceSwitcher?.spaceTopology().stack(id: stackID)?.desktopIDs[safe: index]
        else { return .end }
        return .after(desktopID)
    }

    /// Destroys the desktops a session removed. Their windows were already moved to their
    /// destinations by the transaction commit, so each one goes empty. A desktop still showing
    /// waits for the commit's switch to leave it: macOS would otherwise pick where to go.
    private func removeStagedDesktops(_ removals: [StageStackTransaction.StagedRemoval],
                                      completion: @escaping @Sendable () -> Void) {
        guard let removal = removals.first else {
            completion()
            return
        }
        let remaining = Array(removals.dropFirst())
        if spaceManager.spaceStacks.contains(where: { $0.activeSpaceID == removal.spaceID }) {
            pendingShowingDesktopRemovals.insert(removal.spaceID)
            diag.report("desktop_remove_deferred", details: [
                "space": spaceLabel(forID: removal.spaceID), "reason": "showing",
            ])
            removeStagedDesktops(remaining, completion: completion)
            return
        }
        removeDesktop(spaceID: removal.spaceID) { [weak self] _ in
            self?.removeStagedDesktops(remaining, completion: completion)
        }
    }

    /// Removes a desktop the session merged away while it was showing, once a switch has
    /// left it. Runs on every desktop change; one the user never leaves waits for them to.
    private func removeDepartedShowingDesktops() {
        guard !pendingShowingDesktopRemovals.isEmpty else { return }
        for spaceID in pendingShowingDesktopRemovals {
            guard spaceManager.allSpaces.contains(where: { $0.id == spaceID }) else {
                pendingShowingDesktopRemovals.remove(spaceID)
                continue
            }
            guard !spaceManager.spaceStacks.contains(where: { $0.activeSpaceID == spaceID })
            else { continue }
            pendingShowingDesktopRemovals.remove(spaceID)
            removeDesktop(spaceID: spaceID)
        }
    }

    /// Commits the whole session in the order macOS can follow: create and reorder desktops,
    /// move windows, then remove desktops. The caller switches afterwards, which is what lets a
    /// removed showing desktop go.
    private func commitStagedSession(completion: @escaping @Sendable () -> Void) {
        guard stageStackTransaction.changesDesktops else {
            commitStageStackTransaction(completion: completion)
            return
        }
        committedDesktopIDs = [:]
        applyStagedDesktopEdits { [weak self] in
            guard let self else { return }
            let removals = self.stageStackTransaction.stagedRemovals
            self.commitStageStackTransaction { [weak self] in
                guard let self else { return }
                self.removeStagedDesktops(removals, completion: completion)
            }
        }
    }

    /// Close the overlay but keep the Cmd session alive.
    /// Next Cmd+Tab or Cmd+Option+Tab reopens the overlay.
    private func discardOverlay() {
        guard isSpaceManagerVisible, !isStageStackCommitInFlight else { return }
        defer { activeTutorialScope = nil }
        stageStackTransaction.discard()
        isSpaceManagerVisible = false
        if let tapService = keyboardService as? EventTapKeyboardService {
            tapService.overlayVisible = false
        }
        if let preOverlaySpaceStackID {
            spaceManager.selectSpaceStack(id: preOverlaySpaceStackID)
        }
        selectedSpaceIndex = spaceManager.spaces.firstIndex(where: { $0.id == preOverlaySpaceID }) ?? 0
        selectedWindowIndex = 0
        dismissOverlayPresentation()
        // spaceManagerActive stays true — session continues until Cmd release
        // Cmd+` still space-isolated (intercepted before the overlay gate)
    }

    private func cycleWindow(forward: Bool, wraps: Bool = true) {
        guard isSpaceManagerVisible,
              overlaySpaceManager.spaces.indices.contains(selectedSpaceIndex) else { return }
        let space = overlaySpaceManager.spaces[selectedSpaceIndex]
        guard !space.windows.isEmpty else { return }

        if wraps {
            let step = forward ? 1 : -1
            selectedWindowIndex =
                (selectedWindowIndex + step + space.windows.count) % space.windows.count
        } else {
            let nextIndex = forward
                ? min(selectedWindowIndex + 1, space.windows.count - 1)
                : max(selectedWindowIndex - 1, 0)
            guard nextIndex != selectedWindowIndex else { return }
            selectedWindowIndex = nextIndex
        }
        notifyOverlayUpdated()
    }

    private func cycleSpace(forward: Bool) {
        let spaces = overlaySpaceManager.spaces
        guard isSpaceManagerVisible, !spaces.isEmpty else { return }

        let indices = (activeTutorialScope?.desktopIndices ?? Array(spaces.indices))
            .filter { spaces.indices.contains($0) }
        guard !indices.isEmpty else { return }
        let current = indices.firstIndex(of: selectedSpaceIndex) ?? 0
        selectedSpaceIndex = indices[(current + (forward ? 1 : indices.count - 1)) % indices.count]
        selectedWindowIndex = 0
        notifyOverlayUpdated()
    }

    /// Vertical card navigation leaves every window in place. Skip empty stages, which cannot
    /// highlight a card, and keep the current card position when the destination has one.
    private func selectCardInAdjacentSpace(forward: Bool) {
        guard isSpaceManagerVisible else { return }
        let spaces = overlaySpaceManager.spaces
        let indices = (activeTutorialScope?.desktopIndices ?? Array(spaces.indices))
            .filter { spaces.indices.contains($0) }
            .filter { !spaces[$0].windows.isEmpty }
        guard !indices.isEmpty else { return }
        let next = if forward {
            indices.first(where: { $0 > selectedSpaceIndex }) ?? indices[0]
        } else {
            indices.last(where: { $0 < selectedSpaceIndex }) ?? indices[indices.count - 1]
        }
        guard next != selectedSpaceIndex else { return }
        selectedSpaceIndex = next
        selectedWindowIndex = min(
            selectedWindowIndex,
            overlaySpaceManager.spaces[next].windows.count - 1
        )
        notifyOverlayUpdated()
    }

    private func cycleDisplayStack() {
        guard activeTutorialScope == nil else { return }
        guard isSpaceManagerVisible else { return }
        let previous = spaceManager.selectedSpaceStackID
        spaceManager.selectNextSpaceStack()
        guard spaceManager.selectedSpaceStackID != previous else { return }
        selectedSpaceIndex = spaceManager.spaces.firstIndex(where: {
            $0.id == spaceManager.activeSpaceID
        }) ?? 0
        selectedWindowIndex = 0
        diag.report("display_stack_selected", details: [
            "stackID": spaceManager.selectedSpaceStackID,
            "displayName": spaceManager.selectedSpaceStack?.displayName ?? "unknown",
        ])
        delegate?.spaceControllerDidMutateState(self)
        notifyOverlayUpdated()
    }

    /// Aligns the initially shown stack with the display holding the focused window.
    public func selectSpaceStack(forDisplayID displayID: CGDirectDisplayID) {
        guard let stackID = spaceSwitcher?.spaceTopology().stack(displayID: displayID)?.id,
              stackID != spaceManager.selectedSpaceStackID
        else { return }
        spaceManager.selectSpaceStack(id: stackID)
        selectedSpaceIndex = spaceManager.spaceIndex(id: spaceManager.activeSpaceID) ?? 0
        selectedWindowIndex = 0
    }

    public func jumpToSpace(index: Int) {
        guard activeTutorialScope?.desktopIndices.contains(index) ?? true else { return }
        guard isSpaceManagerVisible,
              overlaySpaceManager.spaces.indices.contains(index) else { return }
        selectedSpaceIndex = index
        selectedWindowIndex = 0
        notifyOverlayUpdated()
    }

    /// Windows can vanish while the overlay is on screen — an app quits, a window closes — and
    /// the selection is an index, so it has to be pulled back in range before the overlay is
    /// redrawn against the shorter space.
    public func handleLiveWindowsRemoved() {
        pruneAltTabEntries()
        let windowCount = overlaySpaceManager.spaces[safe: selectedSpaceIndex]?.windows.count ?? 0
        selectedWindowIndex = max(0, min(selectedWindowIndex, windowCount - 1))
        notifyOverlayUpdated()
    }

    /// The Accessibility destroy notification is the authoritative close result. It removes the
    /// window from both committed state and any still-open transaction; a close request alone
    /// never reaches this path.
    public func recordWindowDestruction(windowID: CGWindowID) {
        let existed = spaceManager.allSpaces.contains { $0.windowIDs.contains(windowID) }
        stageStackTransaction.removeWindow(windowID: windowID)
        for space in spaceManager.allSpaces {
            spaceManager.removeWindow(windowID: windowID, fromSpaceID: space.id)
        }
        removePendingOverlayActions { $0.kind == .closeWindow && $0.sourceWindowID == windowID }
        guard existed else { return }
        delegate?.spaceControllerDidMutateState(self)
        handleLiveWindowsRemoved()
    }

    /// A focused/created modal belonging to an outstanding Q/W request temporarily owns the
    /// interaction. The overlay yields, but its staged moves remain intact until release.
    public func recordOverlayActionAttention(windowID: CGWindowID, ownerPID: pid_t) {
        guard let action = pendingOverlayActions[ownerPID]?.last,
              windowID != action.sourceWindowID
        else { return }
        pendingOverlayActions.removeValue(forKey: ownerPID)

        if isSpaceManagerVisible {
            isSpaceManagerVisible = false
            isOverlaySessionYielded = true
            provisionalPointerTarget = nil
            if let tapService = keyboardService as? EventTapKeyboardService {
                tapService.overlayVisible = false
            }
            dismissOverlayPresentation()
            diag.report("overlay_yielded_to_system_attention", details: [
                "windowID": "\(windowID)",
                "ownerPID": "\(ownerPID)",
            ])
        }

        routeSystemAttention(
            windowID: windowID,
            ownerPID: ownerPID,
            location: spaceSwitcher?.desktopLocation(forWindow: windowID) ?? action.fallbackLocation
        )
    }

    private func routeSystemAttention(
        windowID: CGWindowID,
        ownerPID: pid_t,
        location: DesktopLocation?
    ) {
        pendingSpaceFocus = nil
        guard let location,
              let switcher = spaceSwitcher,
              let stack = switcher.spaceTopology().stack(id: location.stackID),
              let targetIndex = stack.desktopIDs.firstIndex(of: location.desktopID)
        else {
            pendingSystemAttentionFocus = nil
            focusSystemAttention(windowID: windowID, ownerPID: ownerPID)
            return
        }

        if let targetSpaceID = spaceManager.spaceID(stackID: location.stackID, at: targetIndex) {
            spaceManager.selectSpaceStack(id: location.stackID)
            if spaceManager.activeSpaceID != targetSpaceID {
                previousSpaceID = spaceManager.activeSpaceID
                spaceManager.activateSpace(id: targetSpaceID)
                delegate?.spaceControllerDidMutateState(self)
                delegate?.spaceControllerDidSwitchSpace(self)
            }
        }

        guard stack.currentDesktopID != location.desktopID else {
            pendingSystemAttentionFocus = nil
            focusSystemAttention(windowID: windowID, ownerPID: ownerPID)
            return
        }

        // Either transition reveals the destination's remembered front app, so seed it first.
        _ = switcher.setFrontProcess(pid: ownerPID, onDesktop: location.desktopID)
        guard fasterDesktopSwitchingEnabled else {
            let started = switcher.switchToDesktopWithSystemAnimation(location)
            pendingSystemAttentionFocus = started
                ? PendingSystemAttentionFocus(
                    windowID: windowID,
                    ownerPID: ownerPID,
                    location: location
                )
                : nil
            if !started {
                focusSystemAttention(windowID: windowID, ownerPID: ownerPID)
            }
            return
        }

        let settling = switcher.switchToDesktop(location)
        if settling {
            pendingSystemAttentionFocus = PendingSystemAttentionFocus(
                windowID: windowID,
                ownerPID: ownerPID,
                location: location
            )
        } else {
            pendingSystemAttentionFocus = nil
            focusSystemAttention(windowID: windowID, ownerPID: ownerPID)
        }
    }

    /// Drops removed windows from the flat list by filtering the list the user is looking at,
    /// rather than re-deriving it: a fresh `globalWindowOrder()` would be free to reshuffle the
    /// remaining cards under the selector partway through a cycle.
    private func pruneAltTabEntries() {
        guard overlayMode == .altTab else { return }
        let live = Set(overlaySpaceManager.allSpaces.flatMap { $0.windows.map(\.windowID) })
        let selectedWindowID = altTabSelection?.window.windowID
        altTabEntries = altTabEntries.filter { live.contains($0.window.windowID) }
        if let selectedWindowID,
           let index = altTabEntries.firstIndex(where: { $0.window.windowID == selectedWindowID }) {
            altTabSelectionIndex = index
        } else {
            altTabSelectionIndex = min(altTabSelectionIndex, max(0, altTabEntries.count - 1))
        }
        syncStageSelection(toAltTabIndex: altTabSelectionIndex)
    }

    /// Whether the space model may record a window changing spaces.
    ///
    /// The transport is a private-API bridge that fails by doing nothing, so a move it cannot
    /// perform must not update the model either: the stage would sit on one space while the
    /// window stayed on another desktop, persisted, with nothing to correct it. A controller
    /// with no space switcher at all is not backed by desktops, so nothing constrains it.
    private func canRelocate(from: Int, to: Int) -> Bool {
        from == to || spaceSwitcher.map(\.canMoveWindows) ?? true
    }

    /// Puts the window on the desktop backing its new space.
    ///
    /// The space model is the user's intent and has already been updated, so a refused move is
    /// reported rather than rolled back — the next reconcile reads the window's real desktop
    /// and corrects the assignment either way.
    private func relocateToSpaceDesktop(
        windowID: CGWindowID,
        fromSpaceIndex: Int,
        toSpaceIndex: Int,
        completion: @escaping @Sendable () -> Void
    ) {
        guard fromSpaceIndex != toSpaceIndex, let spaceSwitcher else {
            completion()
            return
        }

        guard let stackID = spaceManager.spaceStackID(containingSpaceID: spaceManager.spaces[toSpaceIndex].id),
              let location = spaceSwitcher.spaceTopology().stack(id: stackID)?.location(at: toSpaceIndex)
        else { return }
        spaceSwitcher.moveWindow(windowID: windowID, to: location) {
            [weak self] moved in
            let diag = self?.diag
            let finish: @Sendable () -> Void = {
                if !moved {
                    diag?.report("window_move_failed", details: [
                        "windowID": "\(windowID)",
                        "toDesktop": "\(toSpaceIndex)",
                    ])
                }
                completion()
            }
            if Thread.isMainThread {
                finish()
            } else {
                DispatchQueue.main.async(execute: finish)
            }
        }
    }

    private func moveWindow(direction: SwapDirection) {
        guard isSpaceManagerVisible,
              overlaySpaceManager.spaces.indices.contains(selectedSpaceIndex) else { return }
        let preview = overlaySpaceManager
        let space = preview.spaces[selectedSpaceIndex]
        guard space.windows.indices.contains(selectedWindowIndex) else { return }
        let window = space.windows[selectedWindowIndex]
        guard !TransientWindowIdentity.isTransient(window.ownerBundleID) else { return }

        let targetSpaceIndex: Int
        switch direction {
        case .up:
            guard selectedSpaceIndex > 0 else { return }
            targetSpaceIndex = selectedSpaceIndex - 1
        case .down:
            guard selectedSpaceIndex < preview.spaces.count - 1 else { return }
            targetSpaceIndex = selectedSpaceIndex + 1
        }
        if let scope = activeTutorialScope {
            guard scope.practice == .moveWindow, window.windowID == scope.target.windowID,
                  scope.desktopIndices.contains(targetSpaceIndex) else { return }
        }
        guard canRelocate(from: selectedSpaceIndex, to: targetSpaceIndex) else {
            diag.report("window_move_refused", details: [
                "windowID": "\(window.windowID)",
                "fromSpaceIndex": "\(selectedSpaceIndex)",
                "toSpaceIndex": "\(targetSpaceIndex)",
            ])
            return
        }

        let targetSpaceID = preview.spaces[targetSpaceIndex].id
        stageStackTransaction.spaceMove(
            windowID: window.windowID,
            fromSpaceID: space.id,
            toSpaceID: targetSpaceID,
            windowIndex: 0,
            source: .keyboard,
            activatedAt: clock()
        )
        keyboardWindowMoveSequence += 1
        keyboardWindowMoveAnimation = KeyboardWindowMoveAnimation(
            sequence: keyboardWindowMoveSequence,
            windowID: window.windowID,
            fromSpaceIndex: selectedSpaceIndex,
            fromWindowIndex: selectedWindowIndex,
            toSpaceIndex: targetSpaceIndex,
            toWindowIndex: 0
        )
        diag.report("window_move_previewed_by_key", level: .transient, details: [
            "windowID": "\(window.windowID)",
            "fromSpaceIndex": "\(selectedSpaceIndex)",
            "toSpaceIndex": "\(targetSpaceIndex)",
        ])

        // Follow the moved window to the target space
        selectedSpaceIndex = targetSpaceIndex
        let targetWindows = overlaySpaceManager.spaces[targetSpaceIndex].windows
        selectedWindowIndex = targetWindows.firstIndex(where: { $0.windowID == window.windowID }) ?? 0

        notifyOverlayUpdated()
    }

    private func moveWindowWithinSpace(offset: Int) {
        guard isSpaceManagerVisible,
              overlaySpaceManager.spaces.indices.contains(selectedSpaceIndex) else { return }
        let space = overlaySpaceManager.spaces[selectedSpaceIndex]
        guard space.windows.indices.contains(selectedWindowIndex) else { return }
        let targetIndex = selectedWindowIndex + offset
        guard space.windows.indices.contains(targetIndex) else { return }

        stageStackTransaction.spaceMove(
            windowID: space.windows[selectedWindowIndex].windowID,
            fromSpaceID: space.id,
            toSpaceID: space.id,
            windowIndex: targetIndex,
            source: .keyboard
        )
        selectedWindowIndex = targetIndex

        notifyOverlayUpdated()
    }

    /// The only path from stage-stack preview state to the persisted assignment model.
    private func commitStageStackTransaction(
        completion: @escaping @Sendable () -> Void
    ) {
        let commit = stageStackTransaction.commit(to: &spaceManager)
        tutorialMovedWindowIDs = commit.keyboardWindowIDs.union(commit.pointerWindowIDs)
        guard commit.didMutate else {
            completion()
            return
        }

        guard !commit.relocations.isEmpty else {
            delegate?.spaceControllerDidMutateState(self)
            completion()
            return
        }

        let barrier = WindowRelocationBarrier(
            count: commit.relocations.count,
            completion: { [weak self] in
                guard let self else { return }
                self.delegate?.spaceControllerDidMutateState(self)
                completion()
            }
        )
        for relocation in commit.relocations {
            let event: String
            if commit.keyboardWindowIDs.contains(relocation.windowID) {
                event = "window_moved_by_key"
            } else if commit.pointerWindowIDs.contains(relocation.windowID) {
                event = "window_moved_by_drag"
            } else {
                event = "window_move_committed"
            }
            relocateToSpaceDesktop(
                windowID: relocation.windowID,
                fromSpaceIndex: relocation.fromSpaceIndex,
                toSpaceIndex: relocation.toSpaceIndex,
                completion: { [weak self] in
                    self?.diag.report(event, details: [
                        "windowID": "\(relocation.windowID)",
                        "fromSpaceIndex": "\(relocation.fromSpaceIndex)",
                        "toSpaceIndex": "\(relocation.toSpaceIndex)",
                    ])
                    barrier.arrive()
                }
            )
        }
    }

    /// The overlay stays open so the user can keep working through the space. Assignments are
    /// left alone here: the process-exit monitor makes them dormant once the app actually goes.
    private func quitSelectedApp() {
        guard isSpaceManagerVisible,
              overlaySpaceManager.spaces.indices.contains(selectedSpaceIndex) else { return }
        let space = overlaySpaceManager.spaces[selectedSpaceIndex]
        guard space.windows.indices.contains(selectedWindowIndex) else { return }
        let window = space.windows[selectedWindowIndex]

        guard let ownerPID = window.ownerPID else {
            diag.report("quit_selected_app_skipped", details: [
                "windowID": "\(window.windowID)",
                "bundleID": window.ownerBundleID,
                "reason": "no_pid",
            ])
            return
        }

        let requested = windowService.terminateApp(pid: ownerPID)
        if requested {
            pendingOverlayActions[ownerPID, default: []].append(PendingOverlayAction(
                kind: .quitApplication,
                sourceWindowID: window.windowID,
                fallbackLocation: spaceSwitcher?.desktopLocation(forWindow: window.windowID)
            ))
        }
        diag.report("quit_selected_app", details: [
            "windowID": "\(window.windowID)",
            "bundleID": window.ownerBundleID,
            "ownerPID": "\(ownerPID)",
            "requested": "\(requested)",
        ])
    }

    /// Clears a request after the kernel or workspace confirms exit. The caller makes the
    /// assignments dormant separately; a mere quit request never mutates them.
    public func recordAppTermination(ownerPID: pid_t) {
        guard pendingOverlayActions.removeValue(forKey: ownerPID) != nil else { return }
        diag.report("overlay_action_resolved", details: [
            "ownerPID": "\(ownerPID)",
            "reason": "process_exited",
        ])
    }

    /// The accessibility close action belongs to the selected window, not its owning app. An
    /// accepted close means only that the app took the request; destruction remains a separate
    /// lifecycle event because the app may put a confirmation sheet in between.
    private func closeSelectedWindow() {
        guard isSpaceManagerVisible,
              overlaySpaceManager.spaces.indices.contains(selectedSpaceIndex) else { return }
        let space = overlaySpaceManager.spaces[selectedSpaceIndex]
        guard space.windows.indices.contains(selectedWindowIndex) else { return }
        let window = space.windows[selectedWindowIndex]

        diag.report("close_selected_window", details: [
            "windowID": "\(window.windowID)",
            "bundleID": window.ownerBundleID,
            "cardLabel": window.displayTitle,
            "removed": "false",
        ])
        // Recorded before the app answers: one that puts up a save prompt can show it first, and
        // `recordOverlayActionAttention` ignores a prompt no pending action expects.
        let action = PendingOverlayAction(
            kind: .closeWindow,
            sourceWindowID: window.windowID,
            fallbackLocation: spaceSwitcher?.desktopLocation(forWindow: window.windowID)
        )
        if let ownerPID = window.ownerPID {
            pendingOverlayActions[ownerPID, default: []].append(action)
        }
        windowService.closeWindow(windowID: window.windowID) { [weak self] requested in
            guard !requested else { return }
            let refuse: @Sendable () -> Void = { [weak self] in self?.closeWasRefused(action) }
            if Thread.isMainThread { refuse() } else { DispatchQueue.main.async(execute: refuse) }
        }
    }

    private func closeWasRefused(_ action: PendingOverlayAction) {
        diag.report("close_selected_window_refused", details: ["windowID": "\(action.sourceWindowID)"])
        removePendingOverlayActions { $0.id == action.id }
    }

    private func removePendingOverlayActions(where isResolved: (PendingOverlayAction) -> Bool) {
        pendingOverlayActions = pendingOverlayActions
            .mapValues { $0.filter { !isResolved($0) } }
            .filter { !$0.value.isEmpty }
    }
}

/// Raises complete on the Accessibility raise queue while the delivery they belong to is read on
/// the controller's thread, so the two meet only here.
private final class FocusDeliveryRaise: @unchecked Sendable {
    private let lock = NSLock()
    private var returnedRevision: UInt?
    private var verificationDueRevision: UInt?

    func hasReturnedElseDeferVerification(revision: UInt) -> Bool {
        lock.withLock {
            if returnedRevision == revision { return true }
            verificationDueRevision = revision
            return false
        }
    }

    func markReturnedFindingVerificationDeferred(revision: UInt) -> Bool {
        lock.withLock {
            returnedRevision = revision
            return verificationDueRevision == revision
        }
    }
}
