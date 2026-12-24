import AppKit
import ApplicationServices
import AXPrivate
import CoreGraphics

/// Result of trying to arm a window's lifecycle notifications. An assignment
/// may only be trusted to be removable while its destroy notification is armed.
public enum WindowArmingOutcome: Equatable, Sendable {
    case armed
    case observerUnavailable
    case notificationRejected(Int32)
}

public enum FrontmostAppObservationSource: String, Sendable {
    case startupSnapshot = "startup_snapshot"
    case workspaceActivation = "workspace_activation"
}

public enum WindowActivationEvidence: String, Sendable {
    case observed
    case inferredFromWindowOrder = "inferred_from_window_order"
}

struct AXWindowCreationMetadata: Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let role: String
    let subrole: String
    let isModal: Bool
}

enum AXWindowCreationRead: Equatable, Sendable {
    case resolved(AXWindowCreationMetadata)
    case destroyed
    case unanswered
}

/// One window a destroy notification proved gone, named together with the process that owned
/// it. The bundle ID is only there to survive being written to disk: on reload it is what
/// distinguishes the original owner from whatever process inherited its PID.
struct RetiredWindowRecord: Codable, Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerBundleID: String
}

/// Carries a value the compiler cannot prove Sendable onto a discovery read's queue. Only for
/// values the read uses alone: an AX element, or a closure that reads one.
private struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

public final class WindowDiscoveryService: NSObject, @unchecked Sendable {
    typealias FocusProbeScheduler = @Sendable (
        pid_t,
        @escaping @Sendable (CGWindowID?) -> Void
    ) -> Void

    /// What an app activation reads from WindowServer and Accessibility. Every field is a
    /// cross-process answer, and the window list asks every running app, so it is captured away
    /// from the main queue (KHA-999).
    struct ActivationSnapshot: Sendable {
        let runningPIDs: Set<pid_t>
        let listedWindows: [WindowInfo]
        let windowLocations: [CGWindowID: DesktopLocation]
        let showingDesktopIDs: Set<CGSSpaceID>
        let allWindowIDs: Set<CGWindowID>?
        let windowOwnerPIDs: [CGWindowID: pid_t]?
        let skyLightWindowIDs: Set<CGWindowID>?
        let activatedAppFrontWindowID: CGWindowID?
        let captureStartedAt: UInt64
        let captureNanoseconds: UInt64
    }

    typealias ActivationSnapshotScheduler = (
        _ capture: @escaping @Sendable () -> ActivationSnapshot,
        _ apply: @escaping @Sendable (ActivationSnapshot) -> Void
    ) -> Void

    /// Runs a cross-process read away from the caller, then the main-queue step the read hands
    /// back. Window creation, launch discovery and focus recovery each ask Accessibility, and the
    /// window list asks every running app; on the main queue a slow app froze Debut (KHA-1043).
    typealias DiscoveryReadScheduler = (
        _ read: @escaping @Sendable () -> @Sendable () -> Void
    ) -> Void

    /// Production's lane for discovery reads. Tests construct the service through the internal
    /// initializer, which keeps these reads synchronous unless a test substitutes its own.
    ///
    /// The WindowServer lane, like the activation and desktop snapshots: a slow app can hold
    /// a worker for a full read, and the focus probes' lane must stay free for activation.
    static func scheduleReadOffMain(
        on lane: ExternalCallScheduler.Lane = .windowServer,
        _ read: @escaping @Sendable () -> @Sendable () -> Void
    ) {
        ExternalCallScheduler.shared.schedule(on: lane) {
            let apply = read()
            DispatchQueue.main.async(
                qos: EventTapKeyboardService.deliveryQualityOfService,
                flags: .enforceQoS
            ) { apply() }
        }
    }

    static let focusProbeTimeout: TimeInterval = 0.05
    static let windowCreationRetryDelays: [TimeInterval] = [0.05, 0.1, 0.25, 0.5]
    private static let windowCreationObserverRetryDelays: [TimeInterval] = [0.25, 0.5, 1, 2]
    private let diag: DiagnosticReporter
    private let windowService: any WindowService
    public var onWindowsDiscovered: (([WindowInfo]) -> Void)?
    public var onWindowClosed: ((CGWindowID) -> Void)?
    public var onWindowActivated: ((CGWindowID, WindowActivationEvidence) -> Void)?
    /// Publishes one standard window found from its creation event. This is separate from the
    /// app-launch batch because a creation event is a targeted update, not a complete app list.
    public var onWindowCreated: ((RuntimeWindowSnapshot) -> Void)?
    /// Focus/creation events carry their process identity so an outstanding overlay action can
    /// recognize system UI that needs the interaction without admitting that UI to the model.
    public var onSystemAttentionRequested: ((CGWindowID, pid_t) -> Void)?
    public var onWindowTitleChanged: ((CGWindowID, String) -> Void)?
    public var onWindowResized: ((CGWindowID, CGSize) -> Void)?
    public var onFrontmostAppChanged: ((String?, FrontmostAppObservationSource) -> Void)?
    public var onAppActivated: ((RuntimeWindowSnapshot) -> Void)?
    public var onDesktopsChanged: ((RuntimeWindowSnapshot) -> Void)?
    /// Publishes a window the window server ordered out without minimizing or hiding it, and its
    /// return when it is ordered back in. Each tab of a native tab group is its own window, and
    /// only the selected one stays ordered in.
    public var onWindowOrderChanged: ((RuntimeWindowSnapshot, WindowServerWindowEvent) -> Void)?
    public var onAppTerminated: ((pid_t) -> Void)?
    public var excludedBundleIDs: Set<String> = []
    /// Spaces are desktops, so every snapshot carries the desktop macOS reports for each
    /// window. Without it the reconciler falls back to guessing from the active space.
    public var spaceSwitcher: (any SpaceSwitching)?

    private let focusProbeScheduler: FocusProbeScheduler
    private let activationSnapshotScheduler: ActivationSnapshotScheduler
    private let discoveryReadScheduler: DiscoveryReadScheduler
    private let appReads: PerAppReadQueue
    private let frontmostPIDProvider: @Sendable () -> pid_t?
    private let launchDiscoveryDelay: TimeInterval
    private let processExitMonitor: any ProcessExitMonitoring

    private var knownWindowIDs: Set<CGWindowID> = []
    /// Windows parked because the window server ordered them out, and their owners. Only these
    /// are worth a listing when ordered in: a desktop change orders in every window it shows.
    private var orderedOutWindowOwners: [CGWindowID: pid_t] = [:]
    private var pendingOrderOutWindowIDs: Set<CGWindowID> = []
    /// The order-outs the read now out will judge. Nil while no read is out.
    private var orderOutWindowIDsBeingRead: Set<CGWindowID>?
    private var monitoredProcessIDs: Set<pid_t> = []
    private var handledExitedProcessIDs: Set<pid_t> = []

    /// Windows confirmed to have a destroy notification armed, and those whose
    /// arming failed. Runtime-only: every window re-arms from scratch on launch,
    /// so this never reaches state.json.
    public private(set) var armedWindowIDs: Set<CGWindowID> = []
    public private(set) var unarmedWindowIDs: Set<CGWindowID> = []

    private struct ArmingAttempt: Equatable {
        let pid: pid_t
        let number: Int
    }

    private var armingAttempts: [CGWindowID: ArmingAttempt] = [:]
    private var armingAttemptCount = 0
    /// Destroy notifications for elements no tracked window has yet, kept while their app still
    /// has a window arming: that window's element may be one of these once its answer lands.
    private var destroyedWhileArming: [pid_t: [AXUIElement]] = [:]
    private var windowOwnerPIDs: [CGWindowID: pid_t] = [:] {
        didSet {
            guard windowOwnerPIDs.count != oldValue.count
                || !windowOwnerPIDs.keys.allSatisfy({ oldValue[$0] != nil })
            else { return }
            orderedOutWindowOwners = orderedOutWindowOwners.filter {
                windowOwnerPIDs[$0.key] == $0.value
            }
            windowServerWatchListChanged(from: Set(oldValue.keys))
        }
    }

    /// Windows a destroy notification confirmed are gone, and the process that owned them.
    ///
    /// An app can keep a dismissed window's backing surface in `CGWindowList` for the rest of
    /// its life — Preview's open panel was still listed four minutes after it closed — so the
    /// CG heuristic in `listWindows()` re-admits a window that was just retired unless
    /// something remembers the destruction. The owner is kept because the window server
    /// recycles IDs: the same ID under a different process is a different window and must not
    /// inherit this one's tombstone.
    private var retiredWindowOwners: [CGWindowID: RetiredWindowRecord] = [:] {
        didSet {
            guard retiredWindowOwners != oldValue else { return }
            onRetiredWindowsChanged?(retiredWindowRecords)
        }
    }

    /// Publishes the tombstones as they change so they can be stored on the session's own
    /// schedule. A verdict written only when Debut terminates cleanly is absent from every
    /// kill, while the assignment it overrules is saved throughout the session — so the next
    /// startup reconcile restores a window this service already knows is gone.
    var onRetiredWindowsChanged: (([RetiredWindowRecord]) -> Void)?

    public var retiredWindowIDs: Set<CGWindowID> { Set(retiredWindowOwners.keys) }

    /// The tombstone as a question, for the admission paths that never take a discovery snapshot
    /// and so cannot be covered by `excludingRetired`.
    public func isRetired(windowID: CGWindowID, ownerPID: pid_t) -> Bool {
        retiredWindowOwners[windowID]?.ownerPID == ownerPID
    }

    /// Whether a path that takes no snapshot of its own, such as activation, must refuse this
    /// window: it is retired, or a creation probe holds it back from admission.
    public func isAdmissionRefused(windowID: CGWindowID, ownerPID: pid_t) -> Bool {
        isRetired(windowID: windowID, ownerPID: ownerPID) ||
            creationAdmissionHolds.contains(WindowOwnerIdentity(windowID: windowID, ownerPID: ownerPID))
    }

    /// The tombstones worth carrying to the next launch. The leaked surface outlives Debut, not
    /// just the window, so a verdict scoped to one run lets the startup reconcile bind the dead
    /// surface to a dormant assignment and the ghost returns on every launch.
    var retiredWindowRecords: [RetiredWindowRecord] { Array(retiredWindowOwners.values) }

    /// Restores tombstones written by an earlier run. A window ID and a PID both mean nothing on
    /// their own across a relaunch — macOS reissues both from low numbers — so a record is only
    /// honoured while the PID it names is still running the app it named. Anything else is a
    /// different window that must not inherit this verdict.
    func restoreRetiredWindows(
        _ records: [RetiredWindowRecord],
        runningBundleIDsByPID: [pid_t: String]
    ) {
        retiredWindowOwners = Dictionary(
            uniqueKeysWithValues: records
                .filter { runningBundleIDsByPID[$0.ownerPID] == $0.ownerBundleID }
                .map { ($0.windowID, $0) }
        )
    }

    public var diagnosticTrackingSnapshot: WindowTrackingDiagnosticSnapshot {
        WindowTrackingDiagnosticSnapshot(
            knownWindowIDs: knownWindowIDs,
            armedWindowIDs: armedWindowIDs,
            unarmedWindowIDs: unarmedWindowIDs,
            monitoredProcessIDs: monitoredProcessIDs,
            observedPID: observedPID,
            observerProcessIDs: Set(perAppObservers.keys),
            windowOwners: windowOwnerPIDs.map {
                WindowTrackingDiagnosticSnapshot.WindowOwner(
                    windowID: $0.key,
                    ownerPID: $0.value
                )
            }
        )
    }

    /// Replaces the AX arming step in tests. Production leaves this nil.
    var armingOverride: ((CGWindowID, pid_t) -> WindowArmingOutcome)?

    /// Replaces the AX element lookup in tests. Production leaves this nil.
    var windowElementOverride: ((CGWindowID, pid_t) -> AXUIElement?)?

    /// Replaces the AX size read in tests. Production leaves this nil.
    var windowSizeReader: ((AXUIElement) -> CGSize?)?

    /// Replaces the AX title read in tests. Production leaves this nil.
    var windowTitleReader: ((AXUIElement) -> String?)?

    func isObservingWindowCreation(pid: pid_t) -> Bool {
        windowCreationObservedPIDs.contains(pid)
    }

    /// Replaces the AX focus-observer registration in tests. Production leaves this nil.
    var focusObserverRegistrationOverride: ((pid_t) -> AXError)?

    /// Replaces app-level window-creation registration in tests. Production leaves this nil.
    var windowCreationObserverRegistrationOverride: ((pid_t) -> AXError)?

    /// Replaces retry scheduling in tests so a refused registration can be re-driven
    /// without waiting on wall time. Production leaves this nil.
    var focusObserverRetryScheduler: ((TimeInterval, @escaping () -> Void) -> Void)?

    /// Replaces retry scheduling for app-level window-creation observation in tests.
    /// Production leaves this nil.
    var windowCreationObserverRetryScheduler: ((TimeInterval, @escaping () -> Void) -> Void)?

    /// Replaces the bounded creation-readiness delay in tests. Production leaves this nil.
    var windowCreationRetryScheduler: ((TimeInterval, @escaping () -> Void) -> Void)?

    private let windowServerEvents: (any WindowServerWindowEventSource)?
    private let uptime: @Sendable () -> TimeInterval
    private var focusRules = WindowServerFocusRules()
    /// The WindowServer accepted the focus event, so it names focus and the AX focus observer
    /// stays off: AX reads that app's answer, and Dia missed its 50ms read for one of its
    /// windows 126 times in 147 (KHA-1166).
    private(set) var isWindowServerFocusActive = false
    private var hasSeenWindowServerFocus = false
    /// Activations of apps with tracked windows since the focus tap started, while it has never
    /// spoken. Registration can succeed on a connection that is never sent anything, and then
    /// the AX observer comes back until the first focus event arrives.
    private var activationsWithoutWindowServerFocus = 0
    private var isWindowServerFocusSilent = false
    static let silentWindowServerFocusActivationLimit = 5
    private var isAXFocusObserverEnabled: Bool {
        !isWindowServerFocusActive || isWindowServerFocusSilent
    }
    /// Whether the current activation has named a window yet, through any evidence.
    private var activationAnswered = true
    private var activationFocusAnswer: CGWindowID?
    private var activationStartedAt: UInt64 = 0
    private var activatedBundleID: String?

    // AXObserver for tracking focused window changes within the frontmost app
    private var focusObserver: AXObserver?
    private var observedPID: pid_t?

    /// The app a refused registration is still retrying for, and how many retries it has spent.
    private var pendingFocusObserverPID: pid_t?
    private var focusObserverAttempt = 0
    private var focusObserverRequest = 0
    private var activationProbeGeneration = 0
    private var activatedPID: pid_t?
    private var focusChangeProbeGeneration = 0
    /// Focus-change probes that named a window. Only one of those is fresher than an
    /// activation's answer; a probe that merely started, or answered nothing, is not (KHA-829).
    private var focusChangeDeliveryCount = 0
    private var focusChangeProbePending = false
    /// An activation's answer waiting on a focus-change probe still out, to be published only
    /// if that probe comes back without a window of its own.
    private var heldActivationAnswer: (
        generation: Int,
        pid: pid_t,
        windowID: CGWindowID,
        evidence: WindowActivationEvidence,
        focusDeliveries: Int
    )?
    private var launchProbeGeneration = 0
    private var destructionProbeGeneration = 0
    private var desktopRefreshGeneration = 0

    private struct WindowOwnerIdentity: Hashable {
        let windowID: CGWindowID
        let ownerPID: pid_t
    }

    private struct PendingWindowCreation {
        let resolveMetadata: () -> AXWindowCreationRead
        let startedAt: UInt64
        var identity: WindowOwnerIdentity?
        var systemAttentionRequested: Bool
        /// The latest AX answer was AXUnknown: not yet a window, not yet ruled out.
        var awaitingClassification = false
        /// AppKit answers Debut's own AX on the main thread, so a read of one of Debut's own
        /// elements from a background queue waits on main, and hung the app in KHA-856.
        var readsOnMain = false
    }

    private var pendingWindowCreations: [UUID: PendingWindowCreation] = [:]
    private var creationNotificationsSeen: Set<WindowOwnerIdentity> = []
    private var creationDetectionFailures: [WindowOwnerIdentity: (reason: String, attempts: Int)] = [:]
    /// Creations whose AX element reported AXUnknown and then stopped resolving: the object
    /// died in AX while Core Graphics still listed its surface (KHA-789). Held in memory only,
    /// since an unresolvable element can also be an AX timeout; a new creation event, process
    /// exit or a restart's fresh scan gives the window another chance.
    private var refusedCreations: Set<WindowOwnerIdentity> = []

    /// Windows no full scan may admit yet: a creation probe is still waiting on AX to classify
    /// them, or it saw them die. Scans that race the probe used to publish them regardless.
    private var creationAdmissionHolds: Set<WindowOwnerIdentity> {
        refusedCreations.union(pendingWindowCreations.values.compactMap {
            $0.awaitingClassification ? $0.identity : nil
        })
    }

    // Per-app AXObservers for window lifecycle (destroyed, title changed)
    private var perAppObservers: [pid_t: AXObserver] = [:]
    private var windowCreationObservedPIDs: Set<pid_t> = []
    private var pendingWindowCreationObserverAttempts: [pid_t: Int] = [:]

    /// The AX element behind every armed window, keyed by window ID.
    ///
    /// Raising a window otherwise costs a walk of every running app's window list, so this
    /// doubles as the lookup table that `AccessibilityWindowService` raises through. It is
    /// keyed flat rather than per-app because callers know only the window ID.
    private var trackedWindowElements: [CGWindowID: AXUIElement] = [:]

    public convenience init(
        windowService: any WindowService,
        focusedWindowProvider: (@Sendable (pid_t) -> CGWindowID?)? = nil,
        frontmostPIDProvider: (@Sendable () -> pid_t?)? = nil,
        launchDiscoveryDelay: TimeInterval = 0.5
    ) {
        self.init(
            windowService: windowService,
            focusedWindowProvider: focusedWindowProvider,
            discoveryReadScheduler: { read in Self.scheduleReadOffMain(read) },
            appReadScheduler: { read in Self.scheduleReadOffMain(on: .appTracking, read) },
            frontmostPIDProvider: frontmostPIDProvider,
            launchDiscoveryDelay: launchDiscoveryDelay,
            processExitMonitor: ProcessExitMonitor(),
            windowServerEvents: SkyLightWindowEvents()
        )
    }

    init(
        windowService: any WindowService,
        focusedWindowProvider: (@Sendable (pid_t) -> CGWindowID?)? = nil,
        focusProbeScheduler: FocusProbeScheduler? = nil,
        activationSnapshotScheduler: ActivationSnapshotScheduler? = nil,
        discoveryReadScheduler: DiscoveryReadScheduler? = nil,
        appReadScheduler: @escaping PerAppReadQueue.Scheduler = { read in read()() },
        frontmostPIDProvider: (@Sendable () -> pid_t?)? = nil,
        launchDiscoveryDelay: TimeInterval = 0.5,
        processExitMonitor: any ProcessExitMonitoring,
        windowServerEvents: (any WindowServerWindowEventSource)? = nil,
        uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        diagnosticReporter: DiagnosticReporter = .shared
    ) {
        self.diag = diagnosticReporter
        self.windowService = windowService
        self.windowServerEvents = windowServerEvents
        self.uptime = uptime
        self.discoveryReadScheduler = discoveryReadScheduler ?? { read in read()() }
        self.appReads = PerAppReadQueue(schedule: appReadScheduler)
        if let activationSnapshotScheduler {
            self.activationSnapshotScheduler = activationSnapshotScheduler
        } else if focusProbeScheduler != nil || focusedWindowProvider != nil {
            // Tests that substitute the probe keep activation synchronous unless they also
            // substitute this.
            self.activationSnapshotScheduler = { capture, apply in apply(capture()) }
        } else {
            self.activationSnapshotScheduler = { capture, apply in
                ExternalCallScheduler.shared.schedule(on: .windowServer) {
                    let snapshot = capture()
                    DispatchQueue.main.async(
                        qos: EventTapKeyboardService.deliveryQualityOfService,
                        flags: .enforceQoS
                    ) { apply(snapshot) }
                }
            }
        }
        if let focusProbeScheduler {
            self.focusProbeScheduler = focusProbeScheduler
        } else if let focusedWindowProvider {
            // Test providers are deterministic and preserve the synchronous semantics used by
            // the service's unit tests. Production always takes the worker-queue path below.
            self.focusProbeScheduler = { pid, completion in
                completion(focusedWindowProvider(pid))
            }
        } else {
            self.focusProbeScheduler = { pid, completion in
                ExternalCallScheduler.shared.schedule(on: .accessibility) {
                    let windowID = Self.boundedFocusedWindowID(for: pid)
                    DispatchQueue.main.async(
                        qos: EventTapKeyboardService.deliveryQualityOfService,
                        flags: .enforceQoS
                    ) { completion(windowID) }
                }
            }
        }
        self.frontmostPIDProvider = frontmostPIDProvider ?? {
            windowService.frontmostApplicationPID()
        }
        self.launchDiscoveryDelay = launchDiscoveryDelay
        self.processExitMonitor = processExitMonitor
        super.init()
    }

    /// Retired windows are excluded from every discovery path, not just the one that observed
    /// the destruction — otherwise the CG-only heuristic re-admits the leftover surface on the
    /// very next snapshot, and the window returns as new.
    private func excludingRetired(_ windows: [WindowInfo]) -> [WindowInfo] {
        let holds = creationAdmissionHolds
        guard !retiredWindowOwners.isEmpty || !holds.isEmpty else { return windows }
        return windows.filter {
            retiredWindowOwners[$0.windowID]?.ownerPID != $0.ownerPID &&
                !holds.contains(WindowOwnerIdentity(windowID: $0.windowID, ownerPID: $0.ownerPID))
        }
    }

    private func reportEviction(
        _ window: SpaceWindow,
        fromSpaceID spaceID: UUID,
        in spaceManager: SpaceManager
    ) {
        diag.report("window_evicted", details: [
            "windowID": "\(window.windowID)",
            "bundleID": window.ownerBundleID,
            "windowTitle": window.windowTitle,
            "fromSpace": "\(spaceManager.spaceIndex(id: spaceID) ?? -1)",
            "reason": "excluded",
        ])
    }

    public func discoverRunningWindows() -> [SpaceWindow] {
        excludingRetired(windowService.listWindows())
            .filter { !excludedBundleIDs.contains($0.ownerBundleID) }.map { info in
            SpaceWindow(
                windowID: info.windowID,
                ownerBundleID: info.ownerBundleID,
                ownerName: info.ownerName,
                windowTitle: info.title,
                ownerPID: info.ownerPID
            )
        }
    }

    public func populateInitialWindows(_ spaceManager: inout SpaceManager) {
        let windows = discoverRunningWindows()
        let liveIDs = Set(windows.map(\.windowID))
        let desktopLocations = (spaceSwitcher?.windowLocations() ?? [:])
            .filter { liveIDs.contains($0.key) }

        for window in windows {
            // This path never reaches the reconciler, so the desktop rule is applied here
            // too — otherwise a first run collapses every desktop onto space 1.
            let desktopSpaceID = desktopLocations[window.windowID].flatMap {
                spaceManager.spaceID(stackID: $0.stackID, at: $0.index)
            }
            spaceManager.addWindow(window, toSpaceID: desktopSpaceID ?? spaceManager.activeSpaceID)
            trackAndRegister(windowID: window.windowID, pid: window.ownerPID ?? 0)
        }

        DiagnosticReporter.shared.report("windows_discovered", details: [
            "count": "\(windows.count)",
        ])
    }

    /// Reconcile persisted space windows against live windows.
    /// CGWindowIDs and PIDs are ephemeral — match by (bundleID, title).
    /// Assignments from stopped processes become dormant rather than being deleted.
    /// Unmatched live windows go to the first space.
    public func reconcileWindows(_ spaceManager: inout SpaceManager) {
        let discoveryID = PerformanceRecorder.shared.begin(.windowDiscovery)
        // Each of these answers used to sweep every app's AX windows again, and a launch soon
        // after boot spent 19s here waiting on apps that were still starting (KHA-1047).
        let (
            liveWindows,
            untrackableWindowIDs,
            disqualifiedWindows,
            axContradictedWindowIDs,
            windowServerVerdicts,
            runningApps
        ) = windowService.withSharedAccessibilitySweep {
            (
                excludingRetired(windowService.listWindows()).filter {
                    !excludedBundleIDs.contains($0.ownerBundleID)
                },
                windowService.listUntrackableWindowIDs(),
                windowService.listDisqualifiedWindows(),
                windowService.listAXContradictedWindowIDs(),
                windowService.listWindowServerVerdicts(),
                windowService.listRunningApps()
            )
        }
        let disqualifiedWindowIDs = Set(disqualifiedWindows.keys)
        _ = PerformanceRecorder.shared.end(discoveryID)

        // Explicit AX classification identifies modal, floating, and other
        // auxiliary UI — but it is a snapshot, not a verdict. An app still
        // warming up can describe a user-manageable window this way, and deleting
        // the assignment would make that momentary misreport permanent. Park the
        // placement instead; a later snapshot reclaims it.
        //
        // Core Graphics gets the same treatment for the same reason. Plausibility gates
        // admission, but nothing re-tested a window once it was already assigned, so a window
        // that degraded into a tiny off-layer surface stayed live for as long as its app ran —
        // it is still in CGWindowList, its process is alive, and no destroy notification ever
        // arrives, which is every eviction path there was.
        //
        // Accessibility gets a third channel because its evidence only exists for the desktop
        // on screen. A popup admitted while its desktop was hidden cannot be refused at
        // admission — there was nothing to contradict it with yet — so it has to be reclaimed
        // once the user brings that desktop forward.
        //
        // Parentage gets a fourth because the other three can all miss indefinitely. A dismissed
        // sheet keeps a layer-0 surface on a resolved desktop for the life of its app, so nothing
        // degrades for Core Graphics to catch, no destroy notification arrives, and the AX verdict
        // waits on the user visiting that desktop. The window server names the window it was
        // raised over, from anywhere, and that is the only signal that arrives on its own.
        //
        // The ordered-in bit gets a fifth because not every ghost is parented. Chrome's dismissed
        // omnibox popup names no host window, and the AX verdict that eventually catches it is
        // learned state — so on a first launch, before any verdict has been recorded, this is the
        // only channel that refuses it.
        let classificationID = PerformanceRecorder.shared.begin(
            .windowClassification,
            workload: .init(windows: liveWindows.count)
        )
        // A restored tombstone has to evict, not just refuse. Excluding the dead surface from
        // the snapshot stops it being re-admitted, but the assignment the state file brought
        // back is already live, and no later evidence can reach it: its process is alive, Core
        // Graphics still lists the surface, and the destroy notification it would need has
        // already been and gone.
        for space in spaceManager.allSpaces {
            for window in space.windows where window.ownerPID != nil
                && retiredWindowOwners[window.windowID]?.ownerPID == window.ownerPID {
                spaceManager.removeWindow(windowID: window.windowID, fromSpaceID: space.id)
                diag.report("window_retired", details: [
                    "windowID": "\(window.windowID)",
                    "bundleID": window.ownerBundleID,
                    "windowTitle": window.windowTitle,
                    "fromSpace": "\(spaceManager.spaceIndex(id: space.id) ?? -1)",
                    "reason": "destroyed",
                    "trigger": "startup_restore",
                ])
            }
        }

        // Exclusion has to evict for the same reason. Filtering it out of the snapshot refuses
        // admission but cannot reach an assignment that is already live: absent from every later
        // snapshot, the window is invisible to reconciliation, desktop refreshes and activation
        // alike, so nothing can move it and nothing can remove it. Delete rather than park —
        // dormancy exists to reclaim a placement later, and an excluded app has none to reclaim.
        var evictedBundleIDs: Set<String> = []
        for space in spaceManager.allSpaces {
            for window in space.windows where excludedBundleIDs.contains(window.ownerBundleID) {
                reportEviction(window, fromSpaceID: space.id, in: spaceManager)
                evictedBundleIDs.insert(window.ownerBundleID)
            }
        }
        for assignment in spaceManager.dormantWindowAssignments
        where excludedBundleIDs.contains(assignment.window.ownerBundleID) {
            reportEviction(assignment.window, fromSpaceID: assignment.spaceID, in: spaceManager)
            evictedBundleIDs.insert(assignment.window.ownerBundleID)
        }
        for bundleID in evictedBundleIDs {
            spaceManager.removeAllWindows(forBundleID: bundleID)
        }

        // A verdict that parks an assigned window also refuses an unassigned one, and the same
        // pass has to apply both readings or it disagrees with itself. Parking a window the pass
        // still offers as live undoes the park, because the dormant assignment it creates carries
        // the window's own ID, PID and bundle — the strongest recovery match the reconciler has —
        // so the window is restored before the pass ends. Admitting one that carries a verdict but
        // no assignment yet is the same loop a pass later: it enters as `new`, is parked next
        // pass, and is admitted again on the one after. `listWindows` refuses these too, but it is
        // a separate window-server query taken at a different instant — a sheet dismissed between
        // the two calls is named by one and not the other — so the verdicts read here are what
        // make this pass self-consistent.
        let transientWindowIDs = Set(liveWindows.filter(\.isTransientFullscreen).map(\.windowID))
            .union(spaceManager.allSpaces.flatMap(\.windows).filter {
                TransientWindowIdentity.isTransient($0.ownerBundleID)
            }.map(\.windowID))
        let refusedWindowIDs = untrackableWindowIDs
            .union(disqualifiedWindowIDs)
            .union(axContradictedWindowIDs)
            .union(windowServerVerdicts.parented)
            .union(windowServerVerdicts.orderedOut)
            .subtracting(transientWindowIDs)

        var parkedDormantCount = 0
        for space in spaceManager.allSpaces {
            for windowID in space.windowIDs {
                let reason: String
                if transientWindowIDs.contains(windowID) {
                    continue
                } else if untrackableWindowIDs.contains(windowID) {
                    reason = "untrackable"
                } else if let disqualification = disqualifiedWindows[windowID] {
                    // Still refused as new, and not offered as live, but a collapsed frame is
                    // no reason to take a real window out of the switcher (KHA-786).
                    guard disqualification.evictsAssignedWindow else {
                        diag.report("window_kept_despite_geometry", details: [
                            "windowID": "\(windowID)",
                            "disqualification": disqualification.rawValue,
                            "fromSpace": "\(spaceManager.spaceIndex(id: space.id) ?? -1)",
                        ])
                        continue
                    }
                    reason = "disqualified"
                } else if axContradictedWindowIDs.contains(windowID) {
                    reason = "ax_contradicted"
                } else if windowServerVerdicts.parented.contains(windowID) {
                    reason = "parented"
                } else if windowServerVerdicts.orderedOut.contains(windowID) {
                    reason = "ordered_out"
                } else {
                    continue
                }
                guard let assignment = spaceManager.makeWindowDormant(windowID: windowID) else { continue }
                if reason == "ordered_out", let ownerPID = assignment.window.ownerPID {
                    orderedOutWindowOwners[windowID] = ownerPID
                }
                parkedDormantCount += 1
                diag.report("window_made_dormant", details: [
                    "windowID": "\(windowID)",
                    "bundleID": assignment.window.ownerBundleID,
                    "windowTitle": assignment.window.windowTitle,
                    "fromSpace": "\(spaceManager.spaceIndex(id: assignment.spaceID) ?? -1)",
                    "reason": reason,
                    "disqualification": disqualifiedWindows[windowID]?.rawValue ?? "none",
                ])
            }
        }
        _ = PerformanceRecorder.shared.end(classificationID)

        // An empty snapshot while regular apps are running usually means AX window
        // enumeration failed. Treating it as authoritative would erase every saved
        // space assignment, so leave persisted state intact for runtime PID cleanup.
        let persistedWindowCount = spaceManager.liveWindowCount
        if liveWindows.isEmpty,
           persistedWindowCount > 0,
           !runningApps.isEmpty {
            DiagnosticReporter.shared.report("windows_reconcile_skipped", details: [
                "persistedCount": "\(persistedWindowCount)",
                "reason": "empty_snapshot_with_running_apps",
            ])
            return
        }

        let runningPIDs = Set(runningApps.map(\.pid))
        let runningBundleIDs = Set(runningApps.map(\.bundleID))
        let stoppedPIDs: Set<pid_t> = Set(spaceManager.allSpaces.flatMap(\.windows).compactMap { window -> pid_t? in
            guard let ownerPID = window.ownerPID,
                  !runningPIDs.contains(ownerPID),
                  !runningBundleIDs.contains(window.ownerBundleID)
            else { return nil }
            return ownerPID
        })
        for ownerPID in stoppedPIDs {
            _ = spaceManager.makeWindowsDormant(forOwnerPID: ownerPID)
        }

        // Tracking still covers the parked windows: arming them is what lets a destroy
        // notification retire one for good, and only what the reconciler is offered as live
        // decides what gets an assignment.
        let admittedWindows = liveWindows.filter { !refusedWindowIDs.contains($0.windowID) }

        var reconciler = RuntimeWindowReconciler()
        let result = reconciler.reconcile(
            RuntimeWindowSnapshot(
                liveWindows: admittedWindows,
                allWindowIDs: windowService.listAllWindowIDs(),
                desktopIndexes: desktopIndexes(for: admittedWindows),
                desktopLocations: desktopLocations(for: admittedWindows),
                skyLightWindowIDs: skyLightWindowIDs(),
                windowOwnerPIDs: windowService.listAllWindowOwnerPIDs()
            ),
            spaceManager: &spaceManager
        )
        for info in liveWindows {
            trackAndRegister(windowID: info.windowID, pid: info.ownerPID)
        }

        diag.report("windows_reconciled", details: [
            "liveCount": "\(liveWindows.count)",
            "windowIDsBySpace": SpaceController.encode(spaceManager.spaces.map { $0.windows.map(\.windowID) }),
            "refused": "\(liveWindows.count - admittedWindows.count)",
            "added": "\(result.addedCount)",
            "reassigned": "\(result.reassignedCount)",
            "dormant": "\(spaceManager.dormantWindowAssignments.count)",
            "parked": "\(parkedDormantCount)",
        ])
        for event in result.events {
            var details = event.diagnosticDetails
            details["trigger"] = "startup_reconcile"
            diag.report("window_\(event.kind.rawValue)", details: details)
        }
    }

    public func startObserving() {
        let ws = NSWorkspace.shared
        let nc = ws.notificationCenter

        nc.addObserver(self, selector: #selector(appDidLaunch(_:)),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidTerminate(_:)),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appDidActivate(_:)),
                       name: NSWorkspace.didActivateApplicationNotification, object: nil)
        startWindowServerFocus()

        // Seed frontmost-app state outside the keyboard event-tap callback.
        let front = NSWorkspace.shared.frontmostApplication
        if let front, let info = appInfo(for: front) {
            seedFrontmostApp(info)
        } else {
            onFrontmostAppChanged?(front?.bundleIdentifier, .startupSnapshot)
        }
    }

    /// The app already in front at launch sends no activation, so without a probe here Debut
    /// knew only its bundle. With several of its windows visible that names none of them, and
    /// focus stayed unknown until the user switched apps: a window entering fullscreen in the
    /// meantime was invisible to the next Command-Tab. Probe it exactly as an activation would.
    func seedFrontmostApp(_ app: AppInfo?) {
        guard let app, app.bundleID != "com.thomplth.Debut" else {
            onFrontmostAppChanged?(app?.bundleID, .startupSnapshot)
            if let app {
                installWindowCreationObserver(for: app.pid, bundleID: app.bundleID)
                installFocusObserver(for: app.pid, bundleID: app.bundleID)
            }
            return
        }
        installFocusObserver(for: app.pid, bundleID: app.bundleID)
        handleAppActivation(app, source: .startupSnapshot)
    }

    /// Clears runtime-only observer and process caches without unregistering
    /// workspace notifications. A cache reset can then re-arm every freshly
    /// discovered window as if Debut had just launched.
    public func resetWindowTracking() {
        removeFocusObserver()
        for pid in Array(perAppObservers.keys) {
            removeAppObserver(for: pid)
        }
        processExitMonitor.stopMonitoringAll()
        knownWindowIDs.removeAll()
        armedWindowIDs.removeAll()
        unarmedWindowIDs.removeAll()
        armingAttempts.removeAll()
        destroyedWhileArming.removeAll()
        windowOwnerPIDs.removeAll()
        trackedWindowElements.removeAll()
        monitoredProcessIDs.removeAll()
        retiredWindowOwners.removeAll()
        handledExitedProcessIDs.removeAll()
        pendingWindowCreations.removeAll()
        creationNotificationsSeen.removeAll()
        creationDetectionFailures.removeAll()
        windowCreationObservedPIDs.removeAll()
        pendingWindowCreationObserverAttempts.removeAll()
    }

    // MARK: - Per-window lifecycle tracking

    /// Registers process-exit monitoring and arms window lifecycle notifications.
    /// PID monitoring must not depend on per-window AX success.
    private func trackAndRegister(windowID: CGWindowID, pid: pid_t) {
        registerProcessExitMonitoring(for: pid)
        trackWindow(windowID: windowID, pid: pid)
    }

    /// Public entry point for external callers (e.g., SpaceController adding new windows)
    public func registerTracking(windowID: CGWindowID, pid: pid_t) {
        trackAndRegister(windowID: windowID, pid: pid)
    }

    private func registerProcessExitMonitoring(for pid: pid_t) {
        guard pid > 0, monitoredProcessIDs.insert(pid).inserted else { return }
        handledExitedProcessIDs.remove(pid)
        processExitMonitor.startMonitoring(pid: pid) { [weak self] exitedPID in
            self?.handleProcessExit(pid: exitedPID)
        }
    }

    private func trackWindow(windowID: CGWindowID, pid: pid_t) {
        if retiredWindowOwners[windowID]?.ownerPID == pid { return }
        // A window ID reused by a different process must still be armed: matching by ID
        // alone would trust bookkeeping left over from a process whose exit was missed.
        // An armed window with no element yet must also fall through, because a destroy
        // notification is resolved back to a window ID through its stored element alone;
        // arming succeeds without one, so the lookup has to be retried until it lands.
        if armedWindowIDs.contains(windowID), windowOwnerPIDs[windowID] == pid,
           trackedWindowElements[windowID] != nil { return }

        guard armingAttempts[windowID]?.pid != pid else { return }

        windowOwnerPIDs[windowID] = pid
        armingAttemptCount += 1
        let attempt = ArmingAttempt(pid: pid, number: armingAttemptCount)
        armingAttempts[windowID] = attempt

        let readElement = UncheckedSendable(windowElementOverride ?? Self.axWindowElement)
        let arm = UncheckedSendable(armingOverride)
        let registration = arm.value == nil ? lifecycleRegistration(for: pid) : nil
        appReads.enqueue(for: pid) {
            let element = UncheckedSendable(readElement.value(windowID, pid))
            let result = arm.value.map { LifecycleRegistration.Result(arming: $0(windowID, pid)) }
                ?? registration?.registerWindowLifecycle()
                ?? LifecycleRegistration.Result(arming: .observerUnavailable)
            return { [weak self] in
                guard let self else { return }
                if let registration, let creation = result.creation {
                    self.recordWindowCreationRegistration(creation, by: registration)
                }
                self.finishArming(windowID: windowID, attempt: attempt, element: element.value,
                                  outcome: result.arming)
            }
        }
    }

    private func finishArming(
        windowID: CGWindowID,
        attempt: ArmingAttempt,
        element: AXUIElement?,
        outcome: WindowArmingOutcome
    ) {
        // The window was destroyed, its app exited or tracking was reset while the app was asked.
        guard armingAttempts[windowID] == attempt else { return }
        let pid = attempt.pid
        armingAttempts.removeValue(forKey: windowID)
        let isAlreadyDestroyed = element.map { destroyedWhileArming[pid]?.contains($0) == true } ?? false
        if !armingAttempts.values.contains(where: { $0.pid == pid }) {
            destroyedWhileArming.removeValue(forKey: pid)
        }

        guard outcome == .armed else {
            // Leaving the window out of armedWindowIDs is what allows the next
            // activation to retry. Recording it as tracked regardless is what
            // previously made a transient AX failure permanent.
            unarmedWindowIDs.insert(windowID)
            knownWindowIDs.remove(windowID)
            reportTrackingFailure(windowID: windowID, pid: pid, outcome: outcome)
            return
        }
        if let element { trackedWindowElements[windowID] = element }
        armedWindowIDs.insert(windowID)
        unarmedWindowIDs.remove(windowID)
        knownWindowIDs.insert(windowID)
        if isAlreadyDestroyed, let element { handleWindowDestroyed(element: element) }
    }

    /// Asks one app to report its windows' lifecycle. Every registration waits for the app to
    /// answer, 1.5s by default for one that has stopped, so it belongs in `appReads`.
    ///
    /// Arming needs no per-window element: the registration is on the application, and
    /// `kAXWindows` cannot see a window on a desktop that is not showing, so requiring one
    /// would fail on exactly the windows that are hardest to discover.
    private struct LifecycleRegistration: @unchecked Sendable {
        struct Creation: Sendable {
            let window: AXError
            /// Nil when the app refused the window registration, which is retried with this one.
            let sheet: AXError?
        }

        struct Result: Sendable {
            let arming: WindowArmingOutcome
            var creation: Creation?
        }

        let pid: pid_t
        let observer: AXObserver
        let context: UnsafeMutableRawPointer

        func registerWindowLifecycle() -> Result {
            let target = boundedTarget()
            let destroyed = add(kAXUIElementDestroyedNotification, on: target)
            // Unlike a disposable child-window registration, an existing application-level
            // registration remains authoritative when macOS recycles a window identity.
            guard destroyed == .success || destroyed == .notificationAlreadyRegistered else {
                return Result(arming: .notificationRejected(destroyed.rawValue))
            }
            // A stale title is cosmetic, so it never gates tracking. Neither is a stale size,
            // which only decides how wide the window's card is drawn.
            _ = add(kAXTitleChangedNotification, on: target)
            _ = add(kAXWindowResizedNotification, on: target)
            return Result(arming: .armed, creation: registerWindowCreation(on: target))
        }

        func registerWindowCreation() -> Creation {
            registerWindowCreation(on: boundedTarget())
        }

        private func registerWindowCreation(on target: AXUIElement) -> Creation {
            let window = add(kAXWindowCreatedNotification, on: target)
            guard window == .success || window == .notificationAlreadyRegistered else {
                return Creation(window: window, sheet: nil)
            }
            return Creation(window: window, sheet: add(kAXSheetCreatedNotification, on: target))
        }

        private func boundedTarget() -> AXUIElement {
            WindowDiscoveryService.boundedApplicationElement(for: pid)
        }

        private func add(_ notification: String, on target: AXUIElement) -> AXError {
            AXObserverAddNotification(observer, target, notification as CFString, context)
        }
    }

    private func lifecycleRegistration(for pid: pid_t) -> LifecycleRegistration? {
        getOrCreateObserver(for: pid).map {
            LifecycleRegistration(
                pid: pid,
                observer: $0,
                context: Unmanaged.passUnretained(self).toOpaque()
            )
        }
    }

    private static func boundedApplicationElement(for pid: pid_t) -> AXUIElement {
        let application = lifecycleNotificationTarget(for: pid)
        AXUIElementSetMessagingTimeout(application, AccessibilityWindowService.sweepReadTimeout)
        return application
    }

    private func reportOptionalLifecycleRegistration(
        _ result: AXError,
        notification: String,
        pid: pid_t
    ) {
        guard result != .success, result != .notificationAlreadyRegistered else { return }
        diag.report("window_lifecycle_notification_registration_failed", details: [
            "error": "\(result.rawValue)",
            "notification": notification,
            "ownerPID": "\(pid)",
        ])
    }

    /// Observe descendants through the stable application element. Preview can dispose an
    /// Open panel, keep its CG backing surface, and immediately reuse the same window ID for
    /// another panel; tying lifecycle delivery to either transient child misses the second
    /// disposal. The application-scoped observer survives both child identities.
    static func lifecycleNotificationTarget(for pid: pid_t) -> AXUIElement {
        AXUIElementCreateApplication(pid)
    }

    /// The AX element for an armed window, or nil when it was never armed or has since been
    /// destroyed. Lets the raise path skip scanning every running app.
    public func trackedWindowElement(windowID: CGWindowID) -> AXUIElement? {
        trackedWindowElements[windowID]
    }

    private func reportTrackingFailure(
        windowID: CGWindowID,
        pid: pid_t,
        outcome: WindowArmingOutcome
    ) {
        let step: String
        var axError = "none"
        switch outcome {
        case .armed: return
        case .observerUnavailable: step = "observer_create"
        case .notificationRejected(let error):
            step = "add_destroy_notification"
            axError = "\(error)"
        }
        diag.report("tracking_failed", details: [
            "windowID": "\(windowID)",
            "pid": "\(pid)",
            "step": step,
            "axError": axError,
        ])
    }

    private func getOrCreateObserver(for pid: pid_t) -> AXObserver? {
        if let existing = perAppObservers[pid] {
            return existing
        }
        var observer: AXObserver?
        guard AXObserverCreate(pid, windowLifecycleCallback, &observer) == .success,
              let observer else { return nil }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        perAppObservers[pid] = observer
        return observer
    }

    /// A replacement process can activate before it publishes any windows. Observing creation
    /// cannot depend on first finding a window, because the creation event is precisely what
    /// must make that first window discoverable. Fresh AX servers temporarily refuse the
    /// registration, so use the same bounded backoff shape as focused-window observation.
    private func installWindowCreationObserver(for pid: pid_t, bundleID: String) {
        guard pid > 0,
              bundleID != "com.thomplth.Debut",
              !excludedBundleIDs.contains(bundleID),
              !windowCreationObservedPIDs.contains(pid),
              pendingWindowCreationObserverAttempts[pid] == nil
        else { return }

        registerProcessExitMonitoring(for: pid)
        pendingWindowCreationObserverAttempts[pid] = 0
        attemptWindowCreationObserverInstall(for: pid)
    }

    private func attemptWindowCreationObserverInstall(for pid: pid_t) {
        guard let attempt = pendingWindowCreationObserverAttempts[pid],
              !windowCreationObservedPIDs.contains(pid)
        else { return }

        let register = UncheckedSendable(windowCreationObserverRegistrationOverride)
        let registration = register.value == nil ? lifecycleRegistration(for: pid) : nil
        appReads.enqueue(for: pid) {
            let creation = register.value.map { LifecycleRegistration.Creation(window: $0(pid), sheet: nil) }
                ?? registration?.registerWindowCreation()
                ?? LifecycleRegistration.Creation(window: .cannotComplete, sheet: nil)
            return { [weak self] in
                guard let self else { return }
                if let registration {
                    guard self.perAppObservers[pid] === registration.observer else { return }
                    self.reportWindowCreationRefusals(creation, pid: pid)
                }
                self.finishWindowCreationObserverInstall(for: pid, attempt: attempt, result: creation.window)
            }
        }
    }

    private func finishWindowCreationObserverInstall(for pid: pid_t, attempt: Int, result: AXError) {
        // A window armed meanwhile registers creation too, and a process exit abandons the attempt.
        guard pendingWindowCreationObserverAttempts[pid] == attempt else { return }

        guard result != .success, result != .notificationAlreadyRegistered else {
            windowCreationObservedPIDs.insert(pid)
            pendingWindowCreationObserverAttempts.removeValue(forKey: pid)
            if attempt > 0 {
                diag.report("window_creation_observer_registered", details: [
                    "ownerPID": "\(pid)",
                    "attempts": "\(attempt + 1)",
                ])
                // Creation is only reported from now on. An app that hung through its launch
                // opened its window earlier, after the one launch discovery had given up on it.
                discoverLaunchedWindows(for: pid)
            }
            return
        }

        guard attempt < Self.windowCreationObserverRetryDelays.count else {
            diag.report("window_creation_observer_registration_failed", details: [
                "ownerPID": "\(pid)",
                "error": "\(result.rawValue)",
                "attempts": "\(attempt + 1)",
            ])
            pendingWindowCreationObserverAttempts.removeValue(forKey: pid)
            return
        }

        let delay = Self.windowCreationObserverRetryDelays[attempt]
        pendingWindowCreationObserverAttempts[pid] = attempt + 1
        let retry: @Sendable () -> Void = { [weak self] in
            self?.attemptWindowCreationObserverInstall(for: pid)
        }
        if let windowCreationObserverRetryScheduler {
            windowCreationObserverRetryScheduler(delay, retry)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
        }
    }

    private func recordWindowCreationRegistration(
        _ creation: LifecycleRegistration.Creation,
        by registration: LifecycleRegistration
    ) {
        let pid = registration.pid
        guard perAppObservers[pid] === registration.observer else { return }
        reportWindowCreationRefusals(creation, pid: pid)
        guard creation.window == .success || creation.window == .notificationAlreadyRegistered else { return }
        windowCreationObservedPIDs.insert(pid)
        pendingWindowCreationObserverAttempts.removeValue(forKey: pid)
    }

    private func reportWindowCreationRefusals(_ creation: LifecycleRegistration.Creation, pid: pid_t) {
        reportOptionalLifecycleRegistration(
            creation.window,
            notification: kAXWindowCreatedNotification,
            pid: pid
        )
        if let sheet = creation.sheet {
            reportOptionalLifecycleRegistration(sheet, notification: kAXSheetCreatedNotification, pid: pid)
        }
    }

    private func removeAppObserver(for pid: pid_t) {
        // Arming records are keyed by window, not by observer, so they must be
        // cleared even when no observer was ever created for this app.
        // The tombstones go too: the process that leaked those surfaces is gone, so any
        // future window carrying one of its IDs belongs to something else.
        for windowID in retiredWindowOwners.filter({ $0.value.ownerPID == pid }).keys {
            retiredWindowOwners.removeValue(forKey: windowID)
        }
        let ownedWindowIDs = Set(windowOwnerPIDs.filter { $0.value == pid }.keys)
        knownWindowIDs.subtract(ownedWindowIDs)
        armedWindowIDs.subtract(ownedWindowIDs)
        unarmedWindowIDs.subtract(ownedWindowIDs)
        for windowID in ownedWindowIDs {
            windowOwnerPIDs.removeValue(forKey: windowID)
            trackedWindowElements.removeValue(forKey: windowID)
            armingAttempts.removeValue(forKey: windowID)
        }
        destroyedWhileArming.removeValue(forKey: pid)

        windowCreationObservedPIDs.remove(pid)
        pendingWindowCreationObserverAttempts.removeValue(forKey: pid)

        guard let observer = perAppObservers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    private func pruneTracking(runningPIDs: Set<pid_t>) {
        if let pendingFocusObserverPID, !runningPIDs.contains(pendingFocusObserverPID) {
            self.pendingFocusObserverPID = nil
        }
        if let observedPID, !runningPIDs.contains(observedPID) {
            removeFocusObserver()
        }
        for pid in Array(pendingWindowCreationObserverAttempts.keys) where !runningPIDs.contains(pid) {
            pendingWindowCreationObserverAttempts.removeValue(forKey: pid)
        }
        let stoppedPIDs = perAppObservers.keys.filter { !runningPIDs.contains($0) }
        for pid in stoppedPIDs {
            removeAppObserver(for: pid)
        }
    }

    private static func axWindowElement(for windowID: CGWindowID, pid: pid_t) -> AXUIElement? {
        let axApp = boundedApplicationElement(for: pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else { return nil }
        for axWindow in axWindows {
            var cgID: CGWindowID = 0
            if _AXUIElementGetWindow(axWindow, &cgID) == .success, cgID == windowID {
                return axWindow
            }
        }
        return nil
    }

    func handleWindowDestroyed(element: AXUIElement) {
        guard let windowID = trackedWindowID(for: element) else {
            let pid = Self.ownerPID(of: element)
            if armingAttempts.values.contains(where: { $0.pid == pid }) {
                destroyedWhileArming[pid, default: []].append(element)
            }
            return
        }
        let ownerPID = windowOwnerPIDs[windowID]
        if let ownerPID {
            retiredWindowOwners[windowID] = RetiredWindowRecord(
                windowID: windowID,
                ownerPID: ownerPID,
                ownerBundleID: windowService.listRunningApps()
                    .first { $0.pid == ownerPID }?.bundleID ?? ""
            )
        }
        trackedWindowElements.removeValue(forKey: windowID)
        knownWindowIDs.remove(windowID)
        armedWindowIDs.remove(windowID)
        unarmedWindowIDs.remove(windowID)
        armingAttempts.removeValue(forKey: windowID)
        windowOwnerPIDs.removeValue(forKey: windowID)
        onWindowClosed?(windowID)

        if let ownerPID {
            recoverFocus(afterDestroying: windowID, ownerPID: ownerPID)
        }
    }

    /// Closing a key window does not reliably produce a usable focused-window notification.
    /// Dictionary is a measured case: it restores Settings as key beside its main window, then
    /// silently returns focus to the main window when Settings closes. The destroy notification
    /// is the event that makes that transfer observable, so sample once after retiring the old
    /// identity and credit only a still-live successor in the same still-frontmost process.
    private func recoverFocus(afterDestroying windowID: CGWindowID, ownerPID: pid_t) {
        guard frontmostPIDProvider() == ownerPID else { return }

        destructionProbeGeneration += 1
        let generation = destructionProbeGeneration
        let activationGeneration = activationProbeGeneration
        let focusGeneration = focusChangeProbeGeneration
        let isCurrent: @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.destructionProbeGeneration == generation &&
                self.activationProbeGeneration == activationGeneration &&
                self.focusChangeProbeGeneration == focusGeneration &&
                self.frontmostPIDProvider() == ownerPID
        }
        let windowService = windowService
        focusProbeScheduler(ownerPID) { [weak self] focusedWindowID in
            guard let self,
                  isCurrent(),
                  let focusedWindowID,
                  focusedWindowID != windowID
            else { return }
            self.scheduleDiscoveryRead {
                let listed = windowService.listWindows(ownerPIDs: [ownerPID]).first(where: {
                    $0.windowID == focusedWindowID && $0.ownerPID == ownerPID
                })
                return { [weak self] in
                    // Focus may have moved on while the list was read.
                    guard let self,
                          isCurrent(),
                          let focusedWindow = listed,
                          !self.excludingRetired([focusedWindow]).isEmpty,
                          !self.excludedBundleIDs.contains(focusedWindow.ownerBundleID)
                    else { return }
                    self.trackAndRegister(
                        windowID: focusedWindow.windowID,
                        pid: focusedWindow.ownerPID
                    )
                    self.onWindowActivated?(focusedWindow.windowID, .observed)
                }
            }
        }
    }

    static func isSystemAttentionAXWindow(
        role: String,
        subrole: String,
        isModal: Bool
    ) -> Bool {
        isModal || role == kAXSheetRole as String ||
            subrole == kAXDialogSubrole as String ||
            subrole == kAXSystemDialogSubrole as String
    }

    /// How creation metadata asks Accessibility, replaceable so tests can answer for an app.
    struct AXCreationReader {
        var setTimeout: (AXUIElement, Float) -> Void
        var copy: (AXUIElement, String) -> (AXError, CFTypeRef?)

        static var live: AXCreationReader {
            AXCreationReader(
                setTimeout: { AXUIElementSetMessagingTimeout($0, $1) },
                copy: { element, attribute in
                    var value: CFTypeRef?
                    let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
                    return (result, value)
                }
            )
        }
    }

    /// The app is busy creating the window it just announced, so it is slow to answer about it;
    /// with the ~6s default these reads held their caller for up to 8.2s (KHA-1044). Each element
    /// is bounded before it is asked, and a read that times out ends the attempt as unresolved,
    /// which the probe already retries, rather than paying the bound again for each attribute.
    static func windowCreationMetadata(
        for element: AXUIElement,
        reader: AXCreationReader = .live
    ) -> AXWindowCreationRead {
        var failure: AXWindowCreationRead?
        func read(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
            guard failure == nil else { return nil }
            let (result, value) = reader.copy(element, attribute)
            switch result {
            case .cannotComplete: failure = .unanswered
            case .invalidUIElement: failure = .destroyed
            default: break
            }
            return result == .success ? value : nil
        }

        reader.setTimeout(element, AccessibilityWindowService.sweepReadTimeout)
        let candidate: AXUIElement
        if let role = read(kAXRoleAttribute, of: element) as? String,
           role == kAXWindowRole as String || role == kAXSheetRole as String {
            candidate = element
        } else {
            guard failure == nil,
                  let focused = read(kAXFocusedWindowAttribute, of: element),
                  CFGetTypeID(focused) == AXUIElementGetTypeID()
            else { return failure ?? .unanswered }
            candidate = unsafeDowncast(focused, to: AXUIElement.self)
            reader.setTimeout(candidate, AccessibilityWindowService.sweepReadTimeout)
        }

        var ownerPID: pid_t = 0
        var windowID: CGWindowID = 0
        guard let role = read(kAXRoleAttribute, of: candidate) as? String,
              let subrole = read(kAXSubroleAttribute, of: candidate) as? String,
              AXUIElementGetPid(candidate, &ownerPID) == .success,
              _AXUIElementGetWindow(candidate, &windowID) == .success,
              ownerPID > 0,
              windowID > 0
        else { return failure ?? .unanswered }
        let isModal = read(kAXModalAttribute, of: candidate) as? Bool ?? false
        if let failure { return failure }
        return .resolved(AXWindowCreationMetadata(
            windowID: windowID,
            ownerPID: ownerPID,
            role: role,
            subrole: subrole,
            isModal: isModal
        ))
    }

    static func isPotentialStandardAXWindow(
        role: String,
        subrole: String,
        isModal: Bool
    ) -> Bool {
        role == kAXWindowRole as String &&
            !isModal &&
            (subrole == kAXStandardWindowSubrole as String ||
                subrole == kAXDialogSubrole as String)
    }

    static func isPendingStandardAXWindowClassification(
        role: String,
        subrole: String,
        isModal: Bool
    ) -> Bool {
        role == kAXWindowRole as String &&
            !isModal &&
            subrole == kAXUnknownSubrole as String
    }

    fileprivate func handleWindowCreated(element: AXUIElement, notification: String) {
        var elementPID: pid_t = 0
        // Answered locally from the element itself; it sends nothing to the app.
        let isOwnElement = AXUIElementGetPid(element, &elementPID) == .success &&
            elementPID == ProcessInfo.processInfo.processIdentifier
        beginWindowCreationProbe(
            resolveMetadata: { Self.windowCreationMetadata(for: element) },
            fixedMetadata: nil,
            notification: notification,
            readsOnMain: isOwnElement
        )
    }

    /// Test entry point for an AX element whose answers change between probe attempts.
    func handleWindowCreated(resolvingMetadata: @escaping () -> AXWindowCreationMetadata?) {
        handleWindowCreated(resolvingRead: { resolvingMetadata().map { .resolved($0) } ?? .unanswered })
    }

    func handleWindowCreated(resolvingRead: @escaping () -> AXWindowCreationRead) {
        beginWindowCreationProbe(
            resolveMetadata: resolvingRead,
            fixedMetadata: nil,
            notification: kAXWindowCreatedNotification
        )
    }

    /// Test entry point for the part after AX has supplied the new window identity.
    func handleWindowCreated(_ metadata: AXWindowCreationMetadata) {
        beginWindowCreationProbe(
            resolveMetadata: { .resolved(metadata) },
            fixedMetadata: metadata,
            notification: kAXWindowCreatedNotification
        )
    }

    private func beginWindowCreationProbe(
        resolveMetadata: @escaping () -> AXWindowCreationRead,
        fixedMetadata: AXWindowCreationMetadata?,
        notification: String,
        readsOnMain: Bool = false
    ) {
        let probeID = UUID()
        pendingWindowCreations[probeID] = PendingWindowCreation(
            resolveMetadata: resolveMetadata,
            startedAt: DispatchTime.now().uptimeNanoseconds,
            identity: nil,
            systemAttentionRequested: false,
            readsOnMain: readsOnMain
        )
        var details = [
            "notification": notification,
            "probeID": probeID.uuidString,
        ]
        if let fixedMetadata {
            details["ownerPID"] = "\(fixedMetadata.ownerPID)"
            details["windowID"] = "\(fixedMetadata.windowID)"
        }
        diag.report("window_creation_notification_received", details: details)
        attemptWindowCreationDetection(probeID: probeID, attempt: 1)
    }

    private func scheduleDiscoveryRead(
        onMain: Bool = false,
        _ read: @escaping @Sendable () -> @Sendable () -> Void
    ) {
        if onMain {
            read()()
        } else {
            discoveryReadScheduler(read)
        }
    }

    private func attemptWindowCreationDetection(probeID: UUID, attempt: Int) {
        guard let pending = pendingWindowCreations[probeID] else { return }
        let resolveMetadata = UncheckedSendable(pending.resolveMetadata)
        scheduleDiscoveryRead(onMain: pending.readsOnMain) {
            let read = resolveMetadata.value()
            return { [weak self] in
                self?.applyWindowCreationRead(read, probeID: probeID, attempt: attempt)
            }
        }
    }

    private func applyWindowCreationRead(
        _ read: AXWindowCreationRead,
        probeID: UUID,
        attempt: Int
    ) {
        // The process may have exited, or another probe settled this one, during the read.
        guard var pending = pendingWindowCreations[probeID] else { return }
        guard case let .resolved(metadata) = read else {
            if read == .destroyed {
                reportUnidentifiedAttempt(probeID: probeID, attempt: attempt, reason: "ax_element_destroyed")
                failWindowCreationDetection(
                    probeID: probeID,
                    attempt: attempt,
                    reason: "ax_element_destroyed",
                    metadata: nil
                )
            } else {
                retryWindowCreationDetection(
                    probeID: probeID,
                    attempt: attempt,
                    reason: "ax_identity_unresolved",
                    metadata: nil
                )
            }
            return
        }

        let identity = WindowOwnerIdentity(
            windowID: metadata.windowID,
            ownerPID: metadata.ownerPID
        )
        pending.identity = identity
        pending.awaitingClassification = Self.isPendingStandardAXWindowClassification(
            role: metadata.role,
            subrole: metadata.subrole,
            isModal: metadata.isModal
        )
        pendingWindowCreations[probeID] = pending
        creationNotificationsSeen.insert(identity)
        // A creation event starts a new lifetime; an earlier refusal described the old one.
        refusedCreations.remove(identity)

        if Self.isSystemAttentionAXWindow(
            role: metadata.role,
            subrole: metadata.subrole,
            isModal: metadata.isModal
        ) {
            if !pending.systemAttentionRequested {
                reportWindowCreationAttempt(
                    metadata: metadata,
                    probeID: probeID,
                    attempt: attempt,
                    result: "system_attention"
                )
                pending.systemAttentionRequested = true
                pendingWindowCreations[probeID] = pending
                onSystemAttentionRequested?(metadata.windowID, metadata.ownerPID)
            }
            // A non-modal AXDialog is also a trackable window. Dia reports DevTools this way
            // during creation, then exposes it as a standard window. Keep probing instead of
            // treating the first subrole snapshot as a final exclusion verdict.
            guard Self.isPotentialStandardAXWindow(
                role: metadata.role,
                subrole: metadata.subrole,
                isModal: metadata.isModal
            ) else {
                pendingWindowCreations.removeValue(forKey: probeID)
                return
            }
        }

        // AXUnknown is the absence of a classification, not evidence that the new object is a
        // standard window. Dia emits transient, untitled internal surfaces this way, and Core
        // Graphics briefly gives them every plausible-window signal. Keep re-reading the AX
        // element so a real window can graduate to AXStandardWindow or AXDialog, but do not
        // publish an object whose classification never settles during the bounded probe.
        if Self.isPendingStandardAXWindowClassification(
            role: metadata.role,
            subrole: metadata.subrole,
            isModal: metadata.isModal
        ) {
            retryWindowCreationDetection(
                probeID: probeID,
                attempt: attempt,
                reason: "ax_classification_pending",
                metadata: metadata
            )
            return
        }

        guard Self.isPotentialStandardAXWindow(
            role: metadata.role,
            subrole: metadata.subrole,
            isModal: metadata.isModal
        ) else {
            reportWindowCreationAttempt(
                metadata: metadata,
                probeID: probeID,
                attempt: attempt,
                result: "auxiliary_ignored"
            )
            pendingWindowCreations.removeValue(forKey: probeID)
            return
        }

        if windowOwnerPIDs[metadata.windowID] == metadata.ownerPID {
            reportWindowCreationAttempt(
                metadata: metadata,
                probeID: probeID,
                attempt: attempt,
                result: "already_detected"
            )
            pendingWindowCreations.removeValue(forKey: probeID)
            return
        }

        let windowService = windowService
        let spaceSwitcher = spaceSwitcher
        scheduleDiscoveryRead(onMain: pending.readsOnMain) {
            // Only the new window's owner bears on it; sweeping every app cost 175ms a retry.
            let info = windowService.listWindows(ownerPIDs: [metadata.ownerPID]).first(where: {
                $0.windowID == metadata.windowID && $0.ownerPID == metadata.ownerPID
            })
            let locations = info == nil ? [:] :
                spaceSwitcher?.desktopLocations(forWindows: [metadata.windowID]) ?? [:]
            let refusal = info == nil
                ? windowService.listingRefusal(windowID: metadata.windowID) : nil
            return { [weak self] in
                self?.publishCreatedWindow(
                    info,
                    refusal: refusal,
                    locations: locations,
                    metadata: metadata,
                    probeID: probeID,
                    attempt: attempt
                )
            }
        }
    }

    private func publishCreatedWindow(
        _ listedInfo: WindowInfo?,
        refusal: WindowListingRefusal?,
        locations: [CGWindowID: DesktopLocation],
        metadata: AXWindowCreationMetadata,
        probeID: UUID,
        attempt: Int
    ) {
        guard let pending = pendingWindowCreations[probeID] else { return }
        let identity = WindowOwnerIdentity(windowID: metadata.windowID, ownerPID: metadata.ownerPID)
        // Activation or a desktop scan may have armed the window while the list was read.
        if windowOwnerPIDs[metadata.windowID] == metadata.ownerPID {
            reportWindowCreationAttempt(
                metadata: metadata,
                probeID: probeID,
                attempt: attempt,
                result: "already_detected"
            )
            pendingWindowCreations.removeValue(forKey: probeID)
            return
        }
        guard let info = listedInfo else {
            let refusalDetail = ["refusal": refusal?.rawValue ?? "unknown"]
            // Over 48 hours no retry ever found a window the first attempt missed (KHA-1046).
            // A popup the window server parents, or a surface on a non-application layer, stays
            // that way, so only an answer that can still change is worth asking again.
            if let refusal, refusal.isFinal {
                reportWindowCreationAttempt(
                    metadata: metadata,
                    probeID: probeID,
                    attempt: attempt,
                    result: "window_server_refused",
                    extra: refusalDetail
                )
                creationDetectionFailures[identity] = ("window_server_refused", attempt)
                pendingWindowCreations.removeValue(forKey: probeID)
                return
            }
            retryWindowCreationDetection(
                probeID: probeID,
                attempt: attempt,
                reason: "window_not_listed",
                metadata: metadata,
                extra: refusalDetail
            )
            return
        }
        // Debut admits its own Settings and tutorial windows explicitly. Sending those windows
        // through this generic path as well races the tutorial's replace-and-prepare sequence.
        guard info.ownerBundleID != "com.thomplth.Debut" else {
            reportWindowCreationAttempt(
                metadata: metadata,
                probeID: probeID,
                attempt: attempt,
                result: "self_managed_ignored"
            )
            pendingWindowCreations.removeValue(forKey: probeID)
            return
        }
        guard !excludedBundleIDs.contains(info.ownerBundleID) else {
            reportWindowCreationAttempt(
                metadata: metadata,
                probeID: probeID,
                attempt: attempt,
                result: "excluded_ignored"
            )
            pendingWindowCreations.removeValue(forKey: probeID)
            return
        }

        if spaceSwitcher != nil, locations[metadata.windowID] == nil {
            retryWindowCreationDetection(
                probeID: probeID,
                attempt: attempt,
                reason: "desktop_unresolved",
                metadata: metadata
            )
            return
        }

        // A destroy notification retires the old window lifetime even when Core Graphics keeps
        // its surface. Dia can later reuse that ID in the same process for a new DevTools window.
        // Only this explicit creation notification, after the new window resolves through both
        // discovery layers, is strong enough to start a new lifetime and clear the tombstone.
        if let retired = retiredWindowOwners[metadata.windowID],
           retired.ownerPID == metadata.ownerPID {
            retiredWindowOwners.removeValue(forKey: metadata.windowID)
            diag.report("window_retirement_cleared", details: [
                "bundleID": info.ownerBundleID,
                "ownerPID": "\(metadata.ownerPID)",
                "reason": "creation_event",
                "retiredBundleID": retired.ownerBundleID,
                "windowID": "\(metadata.windowID)",
                "windowTitle": info.title,
            ])
        }

        trackAndRegister(windowID: metadata.windowID, pid: metadata.ownerPID)
        creationDetectionFailures.removeValue(forKey: identity)
        reportWindowCreationAttempt(
            metadata: metadata,
            probeID: probeID,
            attempt: attempt,
            result: "detected",
            extra: ["armed": armingAttempts[metadata.windowID] == nil
                ? "\(armedWindowIDs.contains(metadata.windowID))" : "pending"]
        )
        let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - pending.startedAt
        diag.report("window_creation_detected", details: [
            "attempts": "\(attempt)",
            "bundleID": info.ownerBundleID,
            "elapsedMilliseconds": String(
                format: "%.3f",
                Double(elapsedNanoseconds) / 1_000_000
            ),
            "ownerPID": "\(metadata.ownerPID)",
            "windowID": "\(metadata.windowID)",
            "windowTitle": info.title,
        ])
        pendingWindowCreations.removeValue(forKey: probeID)
        onWindowCreated?(RuntimeWindowSnapshot(
            liveWindows: [info],
            allWindowIDs: nil,
            unarmedWindowIDs: unarmedWindowIDs,
            desktopIndexes: locations.mapValues(\.index),
            desktopLocations: locations,
            skyLightWindowIDs: spaceSwitcher == nil ? nil : Set(locations.keys)
        ))

        guard frontmostPIDProvider() == metadata.ownerPID else { return }
        focusProbeScheduler(metadata.ownerPID) { [weak self] focusedWindowID in
            guard let self,
                  self.frontmostPIDProvider() == metadata.ownerPID,
                  focusedWindowID == metadata.windowID
            else { return }
            self.onWindowActivated?(metadata.windowID, .observed)
        }
    }

    private func retryWindowCreationDetection(
        probeID: UUID,
        attempt: Int,
        reason: String,
        metadata: AXWindowCreationMetadata?,
        extra: [String: String] = [:]
    ) {
        if let metadata {
            reportWindowCreationAttempt(
                metadata: metadata,
                probeID: probeID,
                attempt: attempt,
                result: reason,
                extra: extra,
                level: .transient
            )
        } else {
            reportUnidentifiedAttempt(probeID: probeID, attempt: attempt, reason: reason)
        }

        guard attempt <= Self.windowCreationRetryDelays.count else {
            failWindowCreationDetection(
                probeID: probeID,
                attempt: attempt,
                reason: reason,
                metadata: metadata
            )
            return
        }

        let delay = Self.windowCreationRetryDelays[attempt - 1]
        let work: @Sendable () -> Void = { [weak self] in
            self?.attemptWindowCreationDetection(probeID: probeID, attempt: attempt + 1)
        }
        if let windowCreationRetryScheduler {
            windowCreationRetryScheduler(delay, work)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func reportUnidentifiedAttempt(probeID: UUID, attempt: Int, reason: String) {
        diag.report("window_creation_detection_attempted", level: .transient, details: [
            "attempt": "\(attempt)",
            "probeID": probeID.uuidString,
            "result": reason,
            "windowID": "unresolved",
        ])
    }

    private func failWindowCreationDetection(
        probeID: UUID,
        attempt: Int,
        reason: String,
        metadata: AXWindowCreationMetadata?
    ) {
        if let pending = pendingWindowCreations[probeID], let identity = pending.identity {
            creationDetectionFailures[identity] = (reason, attempt)
            // AXUnknown and then no element at all: the object died in AX. A persistent
            // AXUnknown window keeps resolving and is left to the scans' own evidence.
            if pending.awaitingClassification, metadata == nil {
                refusedCreations.insert(identity)
                diag.report("window_creation_refused", details: [
                    "ownerPID": "\(identity.ownerPID)",
                    "probeID": probeID.uuidString,
                    "reason": "ax_unknown_then_unresolved",
                    "windowID": "\(identity.windowID)",
                ])
            }
        }
        diag.report("window_creation_detection_failed", details: [
            "attempts": "\(attempt)",
            "ownerPID": metadata.map { "\($0.ownerPID)" } ?? "unresolved",
            "probeID": probeID.uuidString,
            "reason": reason,
            "windowID": metadata.map { "\($0.windowID)" } ?? "unresolved",
        ])
        pendingWindowCreations.removeValue(forKey: probeID)
    }

    private func reportWindowCreationAttempt(
        metadata: AXWindowCreationMetadata,
        probeID: UUID,
        attempt: Int,
        result: String,
        extra: [String: String] = [:],
        level: DiagnosticLevel = .lifecycle
    ) {
        var details: [String: String] = [
            "attempt": "\(attempt)",
            "isModal": "\(metadata.isModal)",
            "ownerPID": "\(metadata.ownerPID)",
            "probeID": probeID.uuidString,
            "result": result,
            "role": metadata.role,
            "subrole": metadata.subrole,
            "windowID": "\(metadata.windowID)",
        ]
        details.merge(extra) { _, new in new }
        diag.report("window_creation_detection_attempted", level: level, details: details)
    }

    private func trackedWindowID(for element: AXUIElement) -> CGWindowID? {
        trackedWindowElements.first { CFEqual(element, $0.value) }?.key
    }

    private struct WindowReadKey: Hashable {
        enum Attribute { case title, size }
        let attribute: Attribute
        let element: AXUIElement
    }

    private static func ownerPID(of element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    func handleWindowTitleChanged(element: AXUIElement) {
        guard trackedWindowID(for: element) != nil else { return }
        let window = UncheckedSendable(element)
        let readTitle = UncheckedSendable(windowTitleReader ?? Self.axTitle)
        appReads.enqueue(
            for: Self.ownerPID(of: element),
            key: WindowReadKey(attribute: .title, element: element)
        ) {
            let title = readTitle.value(window.value)
            return { [weak self] in
                guard let self, let title,
                      let windowID = self.trackedWindowID(for: window.value)
                else { return }
                self.onWindowTitleChanged?(windowID, title)
            }
        }
    }

    private static func axTitle(of element: AXUIElement) -> String? {
        AXUIElementSetMessagingTimeout(element, AccessibilityWindowService.sweepReadTimeout)
        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleRef) == .success
        else { return nil }
        return titleRef as? String
    }

    /// A window's size only ever reaches the model through discovery, and resizing a window
    /// runs none of it — the card kept the shape the window had at the last app switch.
    func handleWindowResized(element: AXUIElement) {
        let window = UncheckedSendable(element)
        let readSize = UncheckedSendable(windowSizeReader ?? Self.axSize)
        appReads.enqueue(
            for: Self.ownerPID(of: element),
            key: WindowReadKey(attribute: .size, element: element)
        ) {
            // The notification hands over the window itself, so ask it which window it is rather
            // than looking it up. A stored element is only ever recorded when `kAXWindows` could
            // see the window, which depends on the desktop showing at the time it was armed.
            AXUIElementSetMessagingTimeout(window.value, AccessibilityWindowService.sweepReadTimeout)
            var namedWindowID: CGWindowID = 0
            let isNamed = _AXUIElementGetWindow(window.value, &namedWindowID) == .success
            let reportedWindowID = isNamed ? namedWindowID : nil
            let size = readSize.value(window.value)
            return { [weak self] in
                guard let self, let size,
                      let windowID = reportedWindowID ?? self.trackedWindowID(for: window.value)
                else { return }
                self.onWindowResized?(windowID, size)
            }
        }
    }

    private static func axSize(of element: AXUIElement) -> CGSize? {
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let value = sizeRef, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    // MARK: - AXObserver for focused window changes

    /// An app that is still starting up refuses this registration — measured at -25204 for
    /// nine of nine freshly launched apps, with the AX server not answering for the first
    /// 0.8-2.9s while Debut sees the activation ~0.2s in. There is no notification for an AX
    /// server coming up, so recovery is a bounded retry rather than an event: it stops on the
    /// first success, on the next activation, and after the last delay below.
    private static let focusObserverRetryDelays: [TimeInterval] = [0.25, 0.5, 1, 2]

    func installFocusObserver(for pid: pid_t, bundleID: String) {
        // The exclusion check lives here rather than at the call sites: only one of the two had
        // it, so relaunching while an excluded app was frontmost pointed the observer at it for
        // the whole session, and every focus change inside that app reached the activation path.
        // Leave an observer already installed elsewhere alone — the user has not left that app.
        guard bundleID != "com.thomplth.Debut", !excludedBundleIDs.contains(bundleID) else { return }
        guard isAXFocusObserverEnabled else { return }

        // Skip if already observing this app, or already retrying for it — the launch pass
        // asks again 0.5s after the activation did, and a second chain would only reset the
        // backoff the first one is already working through.
        if observedPID == pid || pendingFocusObserverPID == pid { return }
        removeFocusObserver()

        pendingFocusObserverPID = pid
        focusObserverAttempt = 0
        attemptFocusObserverInstall()
    }

    private func attemptFocusObserverInstall() {
        guard let pid = pendingFocusObserverPID else { return }

        let request = focusObserverRequest
        let register = UncheckedSendable(focusObserverRegistrationOverride)
        let context = UncheckedSendable(Unmanaged.passUnretained(self).toOpaque())
        appReads.enqueue(for: pid) {
            let (result, observer) = register.value.map { ($0(pid), nil) }
                ?? Self.registerFocusObserver(for: pid, context: context.value)
            let registered = UncheckedSendable(observer)
            return { [weak self] in
                self?.finishFocusObserverInstall(for: pid, request: request, result: result,
                                                 observer: registered.value)
            }
        }
    }

    private func finishFocusObserverInstall(
        for pid: pid_t,
        request: Int,
        result: AXError,
        observer: AXObserver?
    ) {
        guard focusObserverRequest == request, pendingFocusObserverPID == pid else { return }
        guard result != .success else {
            if focusObserverAttempt > 0 {
                diag.report("focus_observer_registered", details: [
                    "pid": "\(pid)",
                    "attempts": "\(focusObserverAttempt + 1)",
                ])
            }
            if let observer {
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
                focusObserver = observer
            }
            pendingFocusObserverPID = nil
            observedPID = pid
            return
        }

        guard focusObserverAttempt < Self.focusObserverRetryDelays.count else {
            diag.report("focus_observer_registration_failed", details: [
                "pid": "\(pid)",
                "error": "\(result.rawValue)",
                "attempts": "\(focusObserverAttempt + 1)",
            ])
            pendingFocusObserverPID = nil
            return
        }

        let delay = Self.focusObserverRetryDelays[focusObserverAttempt]
        focusObserverAttempt += 1
        let retry: @Sendable () -> Void = { [weak self] in self?.attemptFocusObserverInstall() }
        if let focusObserverRetryScheduler {
            focusObserverRetryScheduler(delay, retry)
        } else {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
        }
    }

    private static func registerFocusObserver(
        for pid: pid_t,
        context: UnsafeMutableRawPointer
    ) -> (AXError, AXObserver?) {
        var observer: AXObserver?
        let created = AXObserverCreate(pid, focusChangedCallback, &observer)
        guard created == .success, let observer else { return (created, nil) }
        let added = AXObserverAddNotification(
            observer,
            boundedApplicationElement(for: pid),
            kAXFocusedWindowChangedNotification as CFString,
            context
        )
        return (added, added == .success ? observer : nil)
    }

    private func removeFocusObserver() {
        if let observer = focusObserver, let pid = observedPID {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
            let removed = UncheckedSendable(observer)
            appReads.enqueue(for: pid) {
                AXObserverRemoveNotification(
                    removed.value,
                    Self.boundedApplicationElement(for: pid),
                    kAXFocusedWindowChangedNotification as CFString
                )
                return {}
            }
        }
        focusObserverRequest += 1
        focusObserver = nil
        observedPID = nil
        pendingFocusObserverPID = nil
    }

    /// The notification names the window that took focus. Re-reading the app's focused window
    /// instead asks the app again, and Dia missed that 50ms read for one of its windows 126
    /// times in 147, which dropped every switch to it (KHA-1166).
    func handleFocusChanged(notifiedWindow: AXUIElement? = nil) {
        guard let pid = observedPID else { return }
        focusChangeProbeGeneration += 1
        focusChangeProbePending = true
        let generation = focusChangeProbeGeneration
        let activationGeneration = activationProbeGeneration
        let deliver: @Sendable (CGWindowID?) -> Void = { [weak self] windowID in
            guard let self, self.focusChangeProbeGeneration == generation else { return }
            self.focusChangeProbePending = false
            // A fullscreen Space animating in answers the focused-window read with nothing, and
            // it is exactly then that the app's focus notification races its own activation.
            // No answer is no evidence, so the activation's answer stands.
            guard self.observedPID == pid,
                  self.activationProbeGeneration == activationGeneration
            else {
                self.releaseHeldActivationAnswer()
                return
            }
            guard let windowID else {
                self.diag.report("focus_change_unresolved", details: ["ownerPID": "\(pid)"])
                self.releaseHeldActivationAnswer()
                return
            }
            self.heldActivationAnswer = nil
            self.focusChangeDeliveryCount += 1
            self.trackAndRegister(windowID: windowID, pid: pid)
            self.onWindowActivated?(windowID, .observed)
        }
        guard let notifiedWindow else {
            focusProbeScheduler(pid, deliver)
            return
        }
        let element = UncheckedSendable(notifiedWindow)
        let readWindowID = notifiedWindowIDReader
        scheduleDiscoveryRead {
            let windowID = readWindowID(element.value)
            return { [weak self] in
                guard let self, self.focusChangeProbeGeneration == generation else { return }
                if let windowID {
                    deliver(windowID)
                } else {
                    self.focusProbeScheduler(pid, deliver)
                }
            }
        }
    }

    /// Replaces the notified window's ID read in tests. Production reads it with the probe's
    /// timeout, off the main queue.
    var notifiedWindowIDReader: @Sendable (AXUIElement) -> CGWindowID? = { element in
        AXUIElementSetMessagingTimeout(element, Float(WindowDiscoveryService.focusProbeTimeout))
        var windowID: CGWindowID = 0
        guard _AXUIElementGetWindow(element, &windowID) == .success, windowID != 0 else { return nil }
        return windowID
    }

    private func releaseHeldActivationAnswer() {
        guard let held = heldActivationAnswer else { return }
        heldActivationAnswer = nil
        guard held.generation == activationProbeGeneration,
              activatedPID == held.pid,
              focusChangeDeliveryCount == held.focusDeliveries
        else { return }
        onWindowActivated?(held.windowID, held.evidence)
    }

    // MARK: - WindowServer focus

    func startWindowServerFocus() {
        guard let windowServerEvents, !isWindowServerFocusActive else { return }
        let accepted = windowServerEvents.start { [weak self] event, windowID, arrivedAt in
            self?.handleWindowServerEvent(event, windowID: windowID, at: arrivedAt)
        }
        isWindowServerFocusActive = accepted.contains(.windowFocused)
        diag.report("window_server_focus_started", details: [
            "events": accepted.map { "\($0.rawValue)" }.joined(separator: ","),
            "active": "\(isWindowServerFocusActive)",
        ])
        guard isWindowServerFocusActive else { return }
        removeFocusObserver()
        windowServerWatchListChanged(from: [])
    }

    /// Debut is about to front `windowID`, so the activation that follows has a known answer.
    public func noteFocusRequested(windowID: CGWindowID, ownerPID: pid_t) {
        guard isWindowServerFocusActive else { return }
        focusRules.focusRequested(
            windowID: windowID,
            pid: ownerPID,
            frontmostPID: frontmostPIDProvider(),
            now: uptime()
        )
    }

    func handleWindowServerEvent(
        _ event: WindowServerWindowEvent,
        windowID: CGWindowID,
        at arrivedAt: TimeInterval
    ) {
        switch event {
        case .currentSpaceChanged, .activeSpaceChanged:
            focusRules.spaceTransitionBegan(now: arrivedAt)
            traceWindowServerEvent(event, windowID: nil)
        case .windowOrderedOut:
            focusRules.windowOrderedOut(windowID: windowID)
            traceWindowServerEvent(event, windowID: windowID)
            parkIfOrderedOutGhost(windowID: windowID)
        case .windowFocused, .windowOrderedIn:
            guard let pid = windowOwnerPIDs[windowID] else {
                traceWindowServerEvent(event, windowID: windowID)
                return
            }
            if event == .windowOrderedIn { restoreIfParkedOrderedOut(windowID: windowID, pid: pid) }
            if event == .windowFocused { noteWindowServerFocusHeard() }
            let frontmostPID = frontmostPIDProvider()
            let verdict = event == .windowFocused
                ? focusRules.windowFocused(
                    windowID: windowID, pid: pid, frontmostPID: frontmostPID, now: arrivedAt
                )
                : focusRules.windowOrderedIn(
                    windowID: windowID, pid: pid, frontmostPID: frontmostPID, now: arrivedAt
                )
            reportWindowServerFocus(
                event,
                windowID: windowID,
                ownerPID: pid,
                frontmostPID: frontmostPID,
                verdict: verdict,
                at: arrivedAt
            )
            switch verdict {
            case .credited: creditWindowServerFocus(windowID: windowID, pid: pid, publishes: true)
            case .alreadyCredited: creditWindowServerFocus(windowID: windowID, pid: pid, publishes: false)
            default: break
            }
        }
    }

    /// Selecting another tab, or opening one, orders the previous tab out and does nothing else
    /// to it, so the order-out is the only moment its assignment can be parked while Debut runs.
    /// Order-outs arriving while a read is out share the next one.
    private func parkIfOrderedOutGhost(windowID: CGWindowID) {
        guard windowOwnerPIDs[windowID] != nil else { return }
        pendingOrderOutWindowIDs.insert(windowID)
        guard orderOutWindowIDsBeingRead == nil else { return }
        readOrderedOutGhosts()
    }

    private func readOrderedOutGhosts() {
        orderOutWindowIDsBeingRead = pendingOrderOutWindowIDs
        pendingOrderOutWindowIDs = []
        let windowService = windowService
        scheduleDiscoveryRead {
            let ghostWindowIDs = windowService.listWindowServerVerdicts().orderedOut
            return { [weak self] in
                guard let self else { return }
                let candidates = self.orderOutWindowIDsBeingRead ?? []
                self.orderOutWindowIDsBeingRead = nil
                defer { if !self.pendingOrderOutWindowIDs.isEmpty { self.readOrderedOutGhosts() } }
                var parked = Set<CGWindowID>()
                for windowID in candidates.intersection(ghostWindowIDs) {
                    guard let pid = self.windowOwnerPIDs[windowID] else { continue }
                    self.orderedOutWindowOwners[windowID] = pid
                    parked.insert(windowID)
                }
                guard !parked.isEmpty else { return }
                self.onWindowOrderChanged?(RuntimeWindowSnapshot(
                    liveWindows: [],
                    allWindowIDs: nil,
                    orderedOutWindowIDs: parked
                ), .windowOrderedOut)
            }
        }
    }

    /// A read already out may have seen the window before this order-in, so its verdict no
    /// longer stands.
    private func restoreIfParkedOrderedOut(windowID: CGWindowID, pid: pid_t) {
        pendingOrderOutWindowIDs.remove(windowID)
        orderOutWindowIDsBeingRead?.remove(windowID)
        guard orderedOutWindowOwners[windowID] == pid else { return }
        let windowService = windowService
        let spaceSwitcher = spaceSwitcher
        scheduleDiscoveryRead {
            let info = windowService.listWindows(ownerPIDs: [pid]).first { $0.windowID == windowID }
            let locations = info == nil ? [:] :
                spaceSwitcher?.desktopLocations(forWindows: [windowID]) ?? [:]
            return { [weak self] in
                guard let self, let info, self.orderedOutWindowOwners[windowID] == pid else { return }
                let liveWindows = self.excludingRetired([info]).filter {
                    !self.excludedBundleIDs.contains($0.ownerBundleID)
                }
                guard !liveWindows.isEmpty else { return }
                self.orderedOutWindowOwners.removeValue(forKey: windowID)
                self.onWindowOrderChanged?(RuntimeWindowSnapshot(
                    liveWindows: liveWindows,
                    allWindowIDs: nil,
                    unarmedWindowIDs: self.unarmedWindowIDs,
                    desktopIndexes: locations.mapValues(\.index),
                    desktopLocations: locations,
                    skyLightWindowIDs: spaceSwitcher == nil ? nil : Set(locations.keys)
                ), .windowOrderedIn)
            }
        }
    }

    /// Counts as the freshest focus answer, so an activation probe still out yields to it.
    private func creditWindowServerFocus(windowID: CGWindowID, pid: pid_t, publishes: Bool) {
        focusChangeDeliveryCount += 1
        heldActivationAnswer = nil
        if pid == activatedPID {
            activationAnswered = true
            activationFocusAnswer = windowID
        }
        if publishes { onWindowActivated?(windowID, .observed) }
    }

    private func noteWindowServerFocusHeard() {
        activationsWithoutWindowServerFocus = 0
        guard !hasSeenWindowServerFocus else { return }
        hasSeenWindowServerFocus = true
        if isWindowServerFocusSilent {
            isWindowServerFocusSilent = false
            removeFocusObserver()
            diag.report("window_server_focus_resumed")
        }
    }

    private func countActivationWithoutWindowServerFocus() {
        guard !hasSeenWindowServerFocus, !isWindowServerFocusSilent else { return }
        activationsWithoutWindowServerFocus += 1
        guard activationsWithoutWindowServerFocus >= Self.silentWindowServerFocusActivationLimit
        else { return }
        isWindowServerFocusSilent = true
        diag.report("window_server_focus_silent", details: [
            "activations": "\(activationsWithoutWindowServerFocus)",
        ])
    }

    private func windowServerWatchListChanged(from previous: Set<CGWindowID>) {
        guard isWindowServerFocusActive, let windowServerEvents else { return }
        let current = Set(windowOwnerPIDs.keys)
        windowServerEvents.watch(current)
        let removed = previous.subtracting(current)
        if !removed.isEmpty { focusRules.forget(windowIDs: removed) }
        let added = current.subtracting(previous)
        guard !added.isEmpty else { return }
        let source = UncheckedSendable(windowServerEvents)
        scheduleDiscoveryRead {
            let onScreen = source.value.onScreenWindowIDs().intersection(added)
            return { [weak self] in
                guard let self else { return }
                let stillTracked = onScreen.filter { self.windowOwnerPIDs[$0] != nil }
                self.focusRules.windowsSeenOnScreen(stillTracked)
                if DevelopmentMeasurements.isEnabled {
                    self.diag.report("window_server_focus_watch", details: [
                        "watched": "\(self.windowOwnerPIDs.count)",
                        "added": "\(added.count)",
                        "addedOnScreen": "\(stillTracked.count)",
                    ])
                }
            }
        }
    }

    /// Every 808 decision is kept: a wrong MRU head is only explainable from the focus event that
    /// put it there. Order-ins that change nothing, order-outs and Space events are development
    /// tracing, since a desktop change orders in every window it shows.
    private func reportWindowServerFocus(
        _ event: WindowServerWindowEvent,
        windowID: CGWindowID,
        ownerPID: pid_t,
        frontmostPID: pid_t?,
        verdict: WindowServerFocusVerdict,
        at arrivedAt: TimeInterval
    ) {
        let isDecision = event == .windowFocused || verdict == .credited
        guard isDecision || DevelopmentMeasurements.isEnabled else { return }
        var details = [
            "event": event.diagnosticName,
            "windowID": "\(windowID)",
            "ownerPID": "\(ownerPID)",
            "frontmostPID": frontmostPID.map(String.init) ?? "none",
            "verdict": verdict.rawValue,
        ]
        if DevelopmentMeasurements.isEnabled {
            details["activatedPID"] = activatedPID.map(String.init) ?? "none"
            details["activationAgeMilliseconds"] = activationStartedAt == 0 ? "none" : String(
                format: "%.1f",
                Double(DispatchTime.now().uptimeNanoseconds &- activationStartedAt) / 1_000_000
            )
            details["deliveryLagMilliseconds"] = String(format: "%.1f", (uptime() - arrivedAt) * 1000)
            details["knownOnScreen"] = "\(focusRules.isOnScreen(windowID))"
        }
        diag.report("window_server_focus", details: details)
    }

    private func traceWindowServerEvent(_ event: WindowServerWindowEvent, windowID: CGWindowID?) {
        guard DevelopmentMeasurements.isEnabled else { return }
        var details = ["event": event.diagnosticName]
        if let windowID {
            details["windowID"] = "\(windowID)"
            details["ownerPID"] = windowOwnerPIDs[windowID].map(String.init) ?? "untracked"
        }
        diag.report("window_server_event", details: details)
    }

    // MARK: - NSWorkspace notifications

    /// Launch Services leaves hosted foreground processes such as CrossOver's Wine children
    /// bundleless. The window service resolves those children to their signed host identity;
    /// use the same answer for launch and activation notifications so a window created after
    /// startup reaches discovery instead of waiting for an unrelated reconciliation event.
    private func appInfo(for application: NSRunningApplication) -> AppInfo? {
        guard application.activationPolicy == .regular else { return nil }
        let pid = application.processIdentifier
        if pid > 0, let bundleID = application.bundleIdentifier {
            return AppInfo(
                bundleID: bundleID,
                name: application.localizedName ?? bundleID,
                pid: pid,
                isHidden: application.isHidden
            )
        }
        return windowService.listRunningApps().first { candidate in
            if pid > 0 { return candidate.pid == pid }
            return NSRunningApplication(processIdentifier: candidate.pid)?.isEqual(application) == true
        }
    }

    @objc private func appDidLaunch(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let appInfo = appInfo(for: app),
              !excludedBundleIDs.contains(appInfo.bundleID)
        else { return }

        handleAppLaunch(appInfo)
    }

    func handleAppLaunch(_ app: AppInfo) {
        installWindowCreationObserver(for: app.pid, bundleID: app.bundleID)
        AppIconCache.shared.warm(
            bundleIDs: [app.bundleID],
            sizes: AppIconCache.shared.warmSizes,
            badgeSizes: AppIconCache.overlayBadgeIconSizes
        )

        if launchDiscoveryDelay == 0 {
            discoverLaunchedWindows(for: app.pid)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + launchDiscoveryDelay) { [weak self] in
            self?.discoverLaunchedWindows(for: app.pid)
        }
    }

    private func desktopIndexes(for windows: [WindowInfo]) -> [CGWindowID: Int] {
        desktopLocations(for: windows).mapValues(\.index)
    }

    /// One `windowLocations()` call covering every desktop, filtered down to the windows
    /// asked about — not one `SLSCopySpacesForWindows` call per window. `listWindows()`
    /// already calls `windowLocations()` to discover windows outside the active Space, so
    /// this reuses that same per-desktop enumeration for placement instead of re-asking
    /// per window.
    private func desktopLocations(for windows: [WindowInfo]) -> [CGWindowID: DesktopLocation] {
        guard let spaceSwitcher else { return [:] }
        let liveIDs = Set(windows.map(\.windowID))
        return spaceSwitcher.windowLocations().filter { liveIDs.contains($0.key) }
    }

    /// Every window SkyLight places, unfiltered — which `windowLocations().keys` was not, since
    /// that map drops a window found on more than one desktop. Nil without a space switcher,
    /// since an enumeration that was never made must not read as a screen with nothing on it.
    private func skyLightWindowIDs() -> Set<CGWindowID>? {
        spaceSwitcher.map { $0.placedWindowIDs() }
    }

    private func discoverLaunchedWindows(for pid: pid_t) {
        let windowService = windowService
        let focusDeliveries = focusChangeDeliveryCount
        scheduleDiscoveryRead {
            let listedWindows = windowService.listWindows(ownerPIDs: [pid])
            let frontWindowID = windowService.frontmostWindowID(ownerPID: pid)
            return { [weak self] in
                self?.applyLaunchedWindows(
                    listedWindows,
                    frontWindowID: frontWindowID,
                    pid: pid,
                    focusDeliveries: focusDeliveries
                )
            }
        }
    }

    private func applyLaunchedWindows(_ listedWindows: [WindowInfo], frontWindowID: CGWindowID?,
                                      pid: pid_t, focusDeliveries: Int) {
        // Retirement is read at publication, not capture (KHA-789).
        let windows = excludingRetired(listedWindows)
        // Matching by window ID alone would trust stale bookkeeping from a process whose
        // exit was missed, so a reused ID for a different PID must still be (re-)tracked.
        for info in windows where windowOwnerPIDs[info.windowID] != pid {
            trackAndRegister(windowID: info.windowID, pid: pid)
        }

        // Publish the complete app window set as one reconciliation unit so
        // dormant dynamic-title assignments can use one-to-one matching.
        onWindowsDiscovered?(windows)

        guard frontmostPIDProvider() == pid else { return }
        launchProbeGeneration += 1
        let generation = launchProbeGeneration
        focusProbeScheduler(pid) { [weak self] probedWindowID in
            guard let self,
                  self.launchProbeGeneration == generation,
                  self.frontmostPIDProvider() == pid,
                  // An app slow to list its windows can take a second to get here, and a focus
                  // change heard meanwhile is newer than both answers below.
                  self.focusChangeDeliveryCount == focusDeliveries
            else { return }
            // A launching app keys each window as it opens, before Debut tracks it, so the focus
            // events naming them are dropped. Without an AX answer the window in front on screen
            // is the next best evidence; the listing is not in screen order.
            let reportedWindowID = (probedWindowID ?? frontWindowID).flatMap { candidate in
                windows.contains(where: { $0.windowID == candidate }) ? candidate : nil
            }
            guard let focusedWindowID = reportedWindowID ?? windows.first?.windowID else { return }
            self.trackAndRegister(windowID: focusedWindowID, pid: pid)
            self.onWindowActivated?(
                focusedWindowID,
                reportedWindowID == nil ? .inferredFromWindowOrder : .observed
            )
        }
    }

    @objc private func appDidActivate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let appInfo = appInfo(for: app)
        else { return }

        handleAppActivation(appInfo)

        // Move the focus observer to this app
        installFocusObserver(for: appInfo.pid, bundleID: appInfo.bundleID)
    }

    /// Re-reads which desktop every window is on.
    ///
    /// Activation was the only thing that asked, so a window the user dragged to another
    /// desktop kept its old space until they clicked it — the move was invisible in Debut
    /// until then. Deliberately carries no focused window and registers no AX observers:
    /// nothing was activated, and the only question being asked is where things are now.
    public func refreshDesktopAssignments() {
        let liveWindows = excludingRetired(windowService.listWindows()).filter {
            !excludedBundleIDs.contains($0.ownerBundleID)
        }
        reportWindowsDetectedByLaterScan(liveWindows, trigger: "desktop_changed")
        for window in liveWindows where windowOwnerPIDs[window.windowID] != window.ownerPID {
            trackAndRegister(windowID: window.windowID, pid: window.ownerPID)
        }
        onDesktopsChanged?(RuntimeWindowSnapshot(
            liveWindows: liveWindows,
            allWindowIDs: windowService.listAllWindowIDs(),
            unarmedWindowIDs: unarmedWindowIDs,
            desktopIndexes: desktopIndexes(for: liveWindows),
            desktopLocations: desktopLocations(for: liveWindows),
            axContradictedWindowIDs: windowService.listAXContradictedWindowIDs(),
            skyLightWindowIDs: skyLightWindowIDs(),
            windowOwnerPIDs: windowService.listAllWindowOwnerPIDs()
        ))
    }

    /// Production desktop-change handling performs its Core Graphics, AX, and SkyLight snapshot
    /// away from the main queue. The generation check drops an older answer when two display or
    /// desktop events arrive while WindowServer is already under pressure.
    public func refreshDesktopAssignmentsInBackground() {
        desktopRefreshGeneration += 1
        let generation = desktopRefreshGeneration
        let excludedBundleIDs = excludedBundleIDs
        let unarmedWindowIDs = unarmedWindowIDs
        let windowService = windowService
        let spaceSwitcher = spaceSwitcher

        ExternalCallScheduler.shared.schedule(on: .windowServer) { [weak self] in
            let listedWindows = windowService.listWindows().filter { window in
                !excludedBundleIDs.contains(window.ownerBundleID)
            }
            let listedIDs = Set(listedWindows.map(\.windowID))
            let listedLocations = spaceSwitcher?.windowLocations().filter {
                listedIDs.contains($0.key)
            } ?? [:]
            let allWindowIDs = windowService.listAllWindowIDs()
            let windowOwnerPIDs = windowService.listAllWindowOwnerPIDs()
            let axContradictedWindowIDs = windowService.listAXContradictedWindowIDs()
            let skyLightWindowIDs = spaceSwitcher.map { $0.placedWindowIDs() }
            DispatchQueue.main.async(qos: .userInitiated, flags: .enforceQoS) {
                guard let self, self.desktopRefreshGeneration == generation else { return }
                // Retirement and creation holds are read at publication, not capture: a creation
                // notification can arrive while this snapshot was being taken (KHA-789).
                let liveWindows = self.excludingRetired(listedWindows)
                let liveIDs = Set(liveWindows.map(\.windowID))
                let locations = listedLocations.filter { liveIDs.contains($0.key) }
                let snapshot = RuntimeWindowSnapshot(
                    liveWindows: liveWindows,
                    allWindowIDs: allWindowIDs,
                    unarmedWindowIDs: unarmedWindowIDs,
                    desktopIndexes: locations.mapValues(\.index),
                    desktopLocations: locations,
                    axContradictedWindowIDs: axContradictedWindowIDs,
                    skyLightWindowIDs: skyLightWindowIDs,
                    windowOwnerPIDs: windowOwnerPIDs
                )
                self.reportWindowsDetectedByLaterScan(liveWindows, trigger: "desktop_changed")
                for window in liveWindows where
                    self.windowOwnerPIDs[window.windowID] != window.ownerPID {
                    self.trackAndRegister(windowID: window.windowID, pid: window.ownerPID)
                }
                self.onDesktopsChanged?(snapshot)
            }
        }
    }

    func handleAppActivation(
        _ app: AppInfo,
        source: FrontmostAppObservationSource = .workspaceActivation
    ) {
        reportUnansweredActivation(supersededBy: app)
        activationProbeGeneration += 1
        activatedPID = app.pid
        let generation = activationProbeGeneration
        let probeStartedAt = DispatchTime.now().uptimeNanoseconds

        // A switcher is never the app the user switched to. Debut's activation policy used to
        // keep it out of this notification; as a regular app it arrives like anything else, and
        // answering would name Debut the frontmost app every time its own window took focus.
        guard app.bundleID != "com.thomplth.Debut" else {
            activatedPID = nil
            activationAnswered = true
            return
        }
        let pid = app.pid
        let shouldTrackActivation = !excludedBundleIDs.contains(app.bundleID)
        activationAnswered = !shouldTrackActivation
        activationFocusAnswer = nil
        activationStartedAt = probeStartedAt
        activatedBundleID = app.bundleID
        var observedDetails = [
            "bundleID": app.bundleID,
            "ownerPID": "\(app.pid)",
            "source": source.rawValue,
        ]
        if DevelopmentMeasurements.isEnabled {
            observedDetails["trackedWindowIDs"] = windowOwnerPIDs.filter { $0.value == pid }
                .keys.sorted().map(String.init).joined(separator: ",")
            observedDetails["windowServerFocus"] = isWindowServerFocusActive
                ? (isWindowServerFocusSilent ? "silent" : "active") : "off"
        }
        diag.report("app_activation_observed", details: observedDetails)
        onFrontmostAppChanged?(app.bundleID, source)

        let focusDeliveries = focusChangeDeliveryCount
        if isWindowServerFocusActive {
            let windowIDs = Set(windowOwnerPIDs.filter { $0.value == pid }.keys)
            if !windowIDs.isEmpty { countActivationWithoutWindowServerFocus() }
            if let held = focusRules.activationBegan(pid: pid, windowIDs: windowIDs, now: uptime()),
               shouldTrackActivation {
                diag.report("window_server_focus", details: [
                    "event": WindowServerWindowEvent.windowFocused.diagnosticName,
                    "windowID": "\(held)",
                    "ownerPID": "\(pid)",
                    "frontmostPID": "\(pid)",
                    "verdict": WindowServerFocusVerdict.credited.rawValue,
                    "reason": "arrived_before_activation",
                ])
                creditWindowServerFocus(windowID: held, pid: pid, publishes: true)
            }
        }

        guard shouldTrackActivation else {
            finishAppActivation(
                app,
                sampledFocusedWindowID: nil,
                generation: generation,
                probeStartedAt: probeStartedAt,
                source: source
            )
            return
        }
        installWindowCreationObserver(for: app.pid, bundleID: app.bundleID)
        focusProbeScheduler(pid) { [weak self] sampledFocusedWindowID in
            self?.finishAppActivation(
                app,
                sampledFocusedWindowID: sampledFocusedWindowID,
                generation: generation,
                focusDeliveries: focusDeliveries,
                probeStartedAt: probeStartedAt,
                source: source
            )
        }
    }

    private func finishAppActivation(
        _ app: AppInfo,
        sampledFocusedWindowID: CGWindowID?,
        generation: Int,
        focusDeliveries: Int? = nil,
        probeStartedAt: UInt64,
        source: FrontmostAppObservationSource = .workspaceActivation
    ) {
        guard activationProbeGeneration == generation, activatedPID == app.pid else { return }
        let windowService = windowService
        let spaceSwitcher = spaceSwitcher
        let excludedBundleIDs = excludedBundleIDs
        let snapshotScheduledAt = DispatchTime.now().uptimeNanoseconds
        activationSnapshotScheduler({
            let startedAt = DispatchTime.now().uptimeNanoseconds
            let listedWindows = windowService.listWindows().filter {
                !excludedBundleIDs.contains($0.ownerBundleID)
            }
            let listedIDs = Set(listedWindows.map(\.windowID))
            return ActivationSnapshot(
                runningPIDs: Set(windowService.listRunningApps().map(\.pid)),
                listedWindows: listedWindows,
                windowLocations: spaceSwitcher?.windowLocations().filter {
                    listedIDs.contains($0.key)
                } ?? [:],
                showingDesktopIDs: Set(
                    spaceSwitcher?.spaceTopology().stacks.compactMap(\.currentDesktopID) ?? []
                ),
                allWindowIDs: windowService.listAllWindowIDs(),
                windowOwnerPIDs: windowService.listAllWindowOwnerPIDs(),
                skyLightWindowIDs: spaceSwitcher.map { $0.placedWindowIDs() },
                activatedAppFrontWindowID: windowService.frontmostWindowID(ownerPID: app.pid),
                captureStartedAt: startedAt,
                captureNanoseconds: DispatchTime.now().uptimeNanoseconds - startedAt
            )
        }) { [weak self] snapshot in
            self?.applyAppActivation(
                app,
                snapshot: snapshot,
                sampledFocusedWindowID: sampledFocusedWindowID,
                generation: generation,
                focusDeliveries: focusDeliveries,
                probeStartedAt: probeStartedAt,
                snapshotScheduledAt: snapshotScheduledAt,
                source: source
            )
        }
    }

    private func applyAppActivation(
        _ app: AppInfo,
        snapshot: ActivationSnapshot,
        sampledFocusedWindowID: CGWindowID?,
        generation: Int,
        focusDeliveries: Int?,
        probeStartedAt: UInt64,
        snapshotScheduledAt: UInt64,
        source: FrontmostAppObservationSource
    ) {
        // A newer activation may have started while this snapshot was being captured.
        guard activationProbeGeneration == generation, activatedPID == app.pid else { return }
        activationAnswered = true
        let pid = app.pid
        let shouldTrackActivation = !excludedBundleIDs.contains(app.bundleID)
        var runningPIDs = snapshot.runningPIDs
        // The activation notification is authoritative even if Launch Services has not
        // inserted the newly activated process into runningApplications yet.
        runningPIDs.insert(pid)
        pruneTracking(runningPIDs: runningPIDs)
        // Retirement and creation holds are read at publication, not capture (KHA-789).
        let liveWindows = excludingRetired(snapshot.listedWindows).filter {
            !excludedBundleIDs.contains($0.ownerBundleID)
        }
        reportWindowsDetectedByLaterScan(liveWindows, trigger: "app_activation")
        // The full snapshot drives reconciliation, but only the activated app needs
        // a retry when its earlier registration failed. A full scan can also find a window
        // from another app whose creation event was missed; arm only those newly found windows
        // rather than doing cross-process AX work for every window on every switch.
        for window in liveWindows where
            window.ownerPID == pid || windowOwnerPIDs[window.windowID] != window.ownerPID {
            trackAndRegister(windowID: window.windowID, pid: window.ownerPID)
        }
        // AX focus can be nil while an app launches, or can briefly retain the ID of a
        // document window the app just replaced. Trust the early sample only when the
        // activated process still enumerates that window. Next is the app's window in front
        // on screen. The full listing is not in screen order — Dia's windows came back in the
        // same order whichever was on top — so its first window is only a last-resort guess.
        let activatedWindows = liveWindows.filter { $0.ownerPID == pid }
        let activatedWindowIDs = Set(activatedWindows.map(\.windowID))
        let liveIDs = Set(liveWindows.map(\.windowID))
        let liveDesktopLocations = snapshot.windowLocations.filter { liveIDs.contains($0.key) }
        let focusedWindowID: CGWindowID?
        let evidence: WindowActivationEvidence
        if let sampledFocusedWindowID,
           activatedWindowIDs.contains(sampledFocusedWindowID) {
            focusedWindowID = sampledFocusedWindowID
            evidence = .observed
        } else if shouldTrackActivation,
                  let frontWindowID = snapshot.activatedAppFrontWindowID,
                  activatedWindowIDs.contains(frontWindowID) {
            focusedWindowID = frontWindowID
            evidence = .observed
        } else if shouldTrackActivation {
            evidence = .inferredFromWindowOrder
            // CGWindowList orders every desktop's windows together, so the app's first window
            // can sit on a desktop that is not showing. Activation cannot have focused it there,
            // and the controller defers such a report for a desktop change that never comes,
            // which left the previous app at the head of the MRU (KHA-843).
            focusedWindowID = activatedWindows.first(where: { window in
                liveDesktopLocations[window.windowID].map {
                    snapshot.showingDesktopIDs.contains($0.desktopID)
                } ?? true
            })?.windowID ?? activatedWindows.first?.windowID
        } else {
            focusedWindowID = nil
            evidence = .inferredFromWindowOrder
        }
        let elapsedNanoseconds = DispatchTime.now().uptimeNanoseconds - probeStartedAt
        diag.report("app_activation_focus_probed", details: [
            "bundleID": app.bundleID,
            "elapsedMilliseconds": String(format: "%.3f", Double(elapsedNanoseconds) / 1_000_000),
            "evidence": evidence.rawValue,
            "ownerPID": "\(pid)",
            "snapshotMilliseconds": String(
                format: "%.3f",
                Double(snapshot.captureNanoseconds) / 1_000_000
            ),
            "resolvedWindowID": focusedWindowID.map(String.init) ?? "none",
            "sampledWindowID": sampledFocusedWindowID.map(String.init) ?? "none",
            "windowServerWindowID": activationFocusAnswer.map(String.init) ?? "none",
            "focusProbeMilliseconds": Self.milliseconds(from: probeStartedAt, to: snapshotScheduledAt),
            "snapshotQueueMilliseconds": Self.milliseconds(
                from: snapshotScheduledAt,
                to: snapshot.captureStartedAt
            ),
            "source": source.rawValue,
        ])
        if let focusedWindowID {
            trackAndRegister(windowID: focusedWindowID, pid: pid)
        }
        onAppActivated?(RuntimeWindowSnapshot(
            liveWindows: liveWindows,
            allWindowIDs: snapshot.allWindowIDs,
            focusedWindowID: activationFocusAnswer ?? focusedWindowID,
            unarmedWindowIDs: unarmedWindowIDs,
            desktopIndexes: liveDesktopLocations.mapValues(\.index),
            desktopLocations: liveDesktopLocations,
            skyLightWindowIDs: snapshot.skyLightWindowIDs,
            windowOwnerPIDs: snapshot.windowOwnerPIDs
        ))
        guard let focusedWindowID else { return }
        if let focusDeliveries {
            // A focus change reported since this probe started is fresher only once it names a
            // window; until its probe answers, this answer waits rather than being dropped.
            guard focusChangeDeliveryCount == focusDeliveries else {
                diag.report("app_activation_probe_yielded", details: [
                    "ownerPID": "\(pid)",
                    "probedWindowID": "\(focusedWindowID)",
                    "focusWindowID": activationFocusAnswer.map(String.init) ?? "other_app",
                ])
                return
            }
            if focusChangeProbePending {
                heldActivationAnswer = (generation, pid, focusedWindowID, evidence, focusDeliveries)
                return
            }
        }
        onWindowActivated?(focusedWindowID, evidence)
    }

    private static func milliseconds(from start: UInt64, to end: UInt64) -> String {
        String(format: "%.1f", Double(end &- start) / 1_000_000)
    }

    /// An activation superseded before any evidence named its window left the MRU head on the
    /// app before it, so the next Command-Tab from it went one app too far (KHA-1166).
    private func reportUnansweredActivation(supersededBy app: AppInfo) {
        guard !activationAnswered, let pid = activatedPID else { return }
        diag.report("app_activation_unanswered", details: [
            "ownerPID": "\(pid)",
            "bundleID": activatedBundleID ?? "",
            "elapsedMilliseconds": Self.milliseconds(
                from: activationStartedAt,
                to: DispatchTime.now().uptimeNanoseconds
            ),
            "supersededBy": app.bundleID,
        ])
    }

    @objc private func appDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        else { return }

        handleProcessExit(pid: app.processIdentifier)
    }

    /// Central cleanup for both kernel PID-exit events and NSWorkspace's backup signal.
    /// Multiple lifecycle sources may report the same exit, so this must remain idempotent.
    func handleProcessExit(pid: pid_t) {
        guard pid > 0, handledExitedProcessIDs.insert(pid).inserted else { return }

        monitoredProcessIDs.remove(pid)
        processExitMonitor.stopMonitoring(pid: pid)

        // Clean up focus observer if we were observing this app, or still trying to
        if pid == observedPID || pid == pendingFocusObserverPID {
            removeFocusObserver()
        }

        // Clean up per-window lifecycle observer for this app
        removeAppObserver(for: pid)

        pendingWindowCreations = pendingWindowCreations.filter { $0.value.identity?.ownerPID != pid }
        creationNotificationsSeen = creationNotificationsSeen.filter { $0.ownerPID != pid }
        creationDetectionFailures = creationDetectionFailures.filter { $0.key.ownerPID != pid }
        refusedCreations = refusedCreations.filter { $0.ownerPID != pid }

        onAppTerminated?(pid)
    }

    /// A full scan is a safety net, not the normal creation path. A window that first appears
    /// here was not delivered by launch, creation, or focus tracking soon enough. Report the
    /// available observer state before arming it so the diagnostic preserves that failure.
    private func reportWindowsDetectedByLaterScan(
        _ windows: [WindowInfo],
        trigger: String
    ) {
        for window in windows where windowOwnerPIDs[window.windowID] != window.ownerPID {
            let identity = WindowOwnerIdentity(
                windowID: window.windowID,
                ownerPID: window.ownerPID
            )
            let failure = creationDetectionFailures[identity]
            diag.report("window_detection_late", details: [
                "bundleID": window.ownerBundleID,
                "creationAttempts": failure.map { "\($0.attempts)" } ?? "0",
                "creationFailureReason": failure?.reason ?? "none",
                "creationNotificationSeen": "\(creationNotificationsSeen.contains(identity))",
                "focusObserverPresent": "\(observedPID == window.ownerPID)",
                "lifecycleObserverPresent": "\(windowCreationObservedPIDs.contains(window.ownerPID))",
                "ownerPID": "\(window.ownerPID)",
                "trigger": trigger,
                "windowID": "\(window.windowID)",
                "windowTitle": window.title,
            ])
        }
    }

    // MARK: - Helpers

    public func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        Self.boundedFocusedWindowID(for: pid)
    }

    private static func boundedFocusedWindowID(for pid: pid_t) -> CGWindowID? {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, Float(focusProbeTimeout))
        var windowRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &windowRef) == .success else {
            return nil
        }
        guard let windowRef else { return nil }
        let window = windowRef as! AXUIElement
        AXUIElementSetMessagingTimeout(window, Float(focusProbeTimeout))
        var cgWindowID: CGWindowID = 0
        guard _AXUIElementGetWindow(window, &cgWindowID) == .success else {
            return nil
        }
        return cgWindowID
    }

}

// AXObserver C callback — per-window lifecycle (destroyed, title changed, resized)
private func windowLifecycleCallback(
    observer: AXObserver,
    element: AXUIElement,
    notificationName: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let service = Unmanaged<WindowDiscoveryService>.fromOpaque(refcon).takeUnretainedValue()
    let name = notificationName as String
    if name == kAXUIElementDestroyedNotification {
        service.handleWindowDestroyed(element: element)
    } else if name == kAXTitleChangedNotification {
        service.handleWindowTitleChanged(element: element)
    } else if name == kAXWindowResizedNotification {
        service.handleWindowResized(element: element)
    } else if name == kAXWindowCreatedNotification || name == kAXSheetCreatedNotification {
        service.handleWindowCreated(element: element, notification: name)
    }
}

// AXObserver C callback — bridges to WindowDiscoveryService.handleFocusChanged()
private func focusChangedCallback(
    observer: AXObserver,
    element: AXUIElement,
    notificationName: CFString,
    refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let service = Unmanaged<WindowDiscoveryService>.fromOpaque(refcon).takeUnretainedValue()
    service.handleFocusChanged(notifiedWindow: element)
}
