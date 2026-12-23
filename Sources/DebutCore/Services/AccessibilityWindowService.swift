import AppKit
import ApplicationServices
import AXPrivate
import CoreGraphics
import os
import ScreenCaptureKit
import Security

private struct SendableCaptureWindow: @unchecked Sendable {
    let window: SCWindow
}

/// Shared by every capture, so a handle fetched for one batch serves the next (KHA-1080).
private let captureHandles = CaptureHandleCatalog<SendableCaptureWindow>(
    identify: { $0.window.windowID },
    enumerate: { try await ShareableContent.shared.value().content.windows.map(SendableCaptureWindow.init) }
)

private struct ResolvedRunningApplication {
    let application: NSRunningApplication
    let bundleID: String
    let pid: pid_t
}

/// One window Accessibility contradicted, named together with the process that owned it. The
/// bundle ID is only there to survive being written to disk: on reload it is what distinguishes
/// the original owner from whatever process inherited its PID.
struct AXContradictionRecord: Codable, Equatable, Sendable {
    let windowID: CGWindowID
    let ownerPID: pid_t
    let ownerBundleID: String
}

/// Remembers which windows Accessibility has positively contradicted, keyed to the process
/// that owned them at the time.
///
/// The verdict has to outlive the moment that produced it: AX can only contradict a window
/// while its own desktop is showing, so a judgement scoped to that instant is re-admitted by
/// the Core Graphics heuristic as soon as the user switches desktops. The window server
/// recycles IDs, so the owner is half the key — the same ID under a different process is a
/// different window and must not inherit this verdict.
///
/// `clear` is what stops a lasting refusal from becoming a permanent loss: the entry is
/// dropped as soon as AX does name the window, so a misreport heals itself.
struct AXContradictionRegistry {
    private var owners: [CGWindowID: AXContradictionRecord] = [:] {
        didSet { if owners != oldValue { revision += 1 } }
    }

    /// Distinguishes a mutation that changed something from one that did not. `listWindows()`
    /// clears and prunes on every call, so a store driven by "was this mutated" would write on
    /// the overlay-open path; one driven by this writes only when a verdict really moved.
    private(set) var revision = 0

    var windowIDs: Set<CGWindowID> { Set(owners.keys) }

    var records: [AXContradictionRecord] { Array(owners.values) }

    init() {}

    /// Restores verdicts written by an earlier run of Debut. A window ID and a PID both mean
    /// nothing on their own across a relaunch — macOS reissues them from low numbers — so a
    /// record is only honoured while the PID it names is still running the app it named.
    init(records: [AXContradictionRecord], runningBundleIDsByPID: [pid_t: String]) {
        owners = Dictionary(
            uniqueKeysWithValues: records
                .filter { runningBundleIDsByPID[$0.ownerPID] == $0.ownerBundleID }
                .map { ($0.windowID, $0) }
        )
    }

    mutating func record(windowID: CGWindowID, owner: pid_t, bundleID: String) {
        owners[windowID] = AXContradictionRecord(
            windowID: windowID, ownerPID: owner, ownerBundleID: bundleID
        )
    }

    mutating func clear(windowIDs: some Sequence<CGWindowID>) {
        for windowID in windowIDs { owners.removeValue(forKey: windowID) }
    }

    /// Drops verdicts belonging to processes that are gone, so the table cannot grow without
    /// bound across a long session of app restarts.
    mutating func retainOnly(owners liveOwners: Set<pid_t>) {
        owners = owners.filter { liveOwners.contains($0.value.ownerPID) }
    }

    func refuses(windowID: CGWindowID, owner: pid_t) -> Bool {
        owners[windowID]?.ownerPID == owner
    }
}

public final class AccessibilityWindowService: WindowService, @unchecked Sendable {
    private let windowCaptureEnabled: Bool

    /// Supplies the AX element for a window without cross-process lookup. `WindowDiscoveryService`
    /// already holds one per armed window, so wiring this turns a raise from a walk of every
    /// running app's window list into a dictionary read.
    public var windowElementResolver: ((CGWindowID) -> AXUIElement?)?
    var makeKeyWindow: @Sendable (KeyWindowRequest) -> KeyWindowDelivery = FrontProcessManagement.makeKey

    /// The two requests that wait for the window's app, replaceable so a test can hold its answer.
    var raiseElement: @Sendable (AXUIElement) -> Bool = {
        AXUIElementPerformAction($0, kAXRaiseAction as CFString) == .success
    }
    var pressCloseButton: @Sendable (AXUIElement) -> Bool = AccessibilityWindowService.pressCloseButton

    /// Replaces the running-app scan in tests. Production leaves this nil.
    var elementScanOverride: ((CGWindowID) -> AXUIElement?)?

    /// Called each time every app's AX windows are actually swept, so a test can count them.
    var onFullAccessibilitySweep: (() -> Void)?

    /// Where a window's desktop comes from. `kAXWindows` only reports windows on the active
    /// Space, so an AX-unknown window on another desktop still needs a way to resolve to
    /// exactly one desktop before the CG heuristic in `listWindows()` will trust it.
    public var spaceSwitcher: (any SpaceSwitching)?

    /// Serial, so raises reach apps in the order they were asked for.
    private let raiseQueue = DispatchQueue(label: "com.thomplth.Debut.accessibility-raise",
                                           qos: .userInteractive)
    private let contradictionLock = NSLock()
    private var contradictions = AXContradictionRegistry()

    private let ownWindowLock = NSLock()
    private var consentedOwnWindowIDs: Set<CGWindowID> = []

    /// Admits or withdraws one of Debut's own windows. As a regular application Debut is
    /// enumerated like any other app, so without consent the overlay — which joins every Space —
    /// would be managed as a window and render inside itself.
    public func setOwnWindowConsent(_ consented: Bool, windowID: CGWindowID) {
        ownWindowLock.withLock {
            if consented {
                consentedOwnWindowIDs.insert(windowID)
            } else {
                consentedOwnWindowIDs.remove(windowID)
            }
        }
    }

    static func admitsWindow(
        windowID: CGWindowID,
        ownerPID: pid_t,
        currentPID: pid_t,
        consentedOwnWindowIDs: Set<CGWindowID>
    ) -> Bool {
        ownerPID != currentPID || consentedOwnWindowIDs.contains(windowID)
    }

    /// The verdicts worth carrying to the next launch, and the ones a previous launch left.
    /// Without this the dormant assignment for a ghost outlives the reason it was parked, and
    /// the startup reconcile restores the ghost before AX ever gets a chance to object again.
    var contradictionRecords: [AXContradictionRecord] {
        contradictionLock.withLock { contradictions.records }
    }

    func restoreContradictions(
        _ records: [AXContradictionRecord],
        runningBundleIDsByPID: [pid_t: String]
    ) {
        contradictionLock.withLock {
            contradictions = AXContradictionRegistry(
                records: records, runningBundleIDsByPID: runningBundleIDsByPID
            )
        }
    }

    /// Publishes the verdicts as they change, for the same reason tombstones are published:
    /// one written only at clean termination is lost to every kill, while the assignment it
    /// overrules is saved throughout the session.
    var onContradictionsChanged: (([AXContradictionRecord]) -> Void)?

    /// Mutates the registry under the lock and reports only a mutation that changed it. The
    /// callback runs outside the lock so a store cannot re-enter it.
    private func mutateContradictions(_ body: (inout AXContradictionRegistry) -> Void) {
        let changed: [AXContradictionRecord]? = contradictionLock.withLock {
            let before = contradictions.revision
            body(&contradictions)
            return contradictions.revision == before ? nil : contradictions.records
        }
        if let changed { onContradictionsChanged?(changed) }
    }

    public init(
        windowCaptureEnabled: Bool = ProcessInfo.processInfo.environment["DEBUT_DISABLE_WINDOW_PREVIEWS"] != "1"
    ) {
        self.windowCaptureEnabled = windowCaptureEnabled
    }

    // MARK: - App-level

    public func listRunningApps() -> [AppInfo] {
        resolvedRunningApplications().map { resolved in
            let app = resolved.application
            return AppInfo(
                bundleID: resolved.bundleID,
                name: app.localizedName ?? resolved.bundleID,
                pid: resolved.pid,
                isHidden: app.isHidden
            )
        }
    }

    public func frontWindow(windowID: CGWindowID, ownerPID: pid_t) -> Bool {
        FrontProcessManagement.front(windowID: windowID, ownerPID: ownerPID)
    }

    public func frontWindowWithTrace(
        windowID: CGWindowID,
        ownerPID: pid_t
    ) -> FrontWindowDeliveryTrace {
        FrontProcessManagement.frontWithTrace(windowID: windowID, ownerPID: ownerPID)
    }

    public func frontProcessWithTrace(
        windowID: CGWindowID,
        ownerPID: pid_t
    ) -> FrontWindowDeliveryTrace {
        FrontProcessManagement.frontProcessWithTrace(windowID: windowID, ownerPID: ownerPID)
    }

    public func frontmostApplicationPID() -> pid_t? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.processIdentifier > 0 { return app.processIdentifier }
        return Self.processIdentifier(for: app, candidateOwnerPIDs: Self.cgOwnerPIDs())
    }

    public func frontmostWindowID(ownerPID: pid_t) -> CGWindowID? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[CFString: Any]]
        else { return nil }
        return Self.frontmostManageableWindowID(ownerPID: ownerPID, in: windows)
    }

    public func focusObservation(ownerPID: pid_t) -> WindowFocusObservation {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[CFString: Any]]
        else {
            return WindowFocusObservation(
                frontmostApplicationPID: frontmostApplicationPID(),
                axFocusedWindowID: Self.boundedFocusedWindowID(for: ownerPID),
                visibleWindows: []
            )
        }
        return WindowFocusObservation(
            frontmostApplicationPID: frontmostApplicationPID(),
            axFocusedWindowID: Self.boundedFocusedWindowID(for: ownerPID),
            visibleWindows: Self.visibleWindowZOrder(ownerPID: ownerPID, in: windows)
        )
    }

    /// Core Graphics returns this array front-to-back. Restricting the answer to visible,
    /// manageable windows makes it a statement about the app window the user actually sees,
    /// rather than an AX focus flag that may move without the z-order following it, or a
    /// toolbar strip the app floats above its document window.
    static func frontmostManageableWindowID(
        ownerPID: pid_t,
        in windows: [[CFString: Any]]
    ) -> CGWindowID? {
        WindowFocusObservation(
            frontmostApplicationPID: nil,
            axFocusedWindowID: nil,
            visibleWindows: visibleWindowZOrder(ownerPID: ownerPID, in: windows)
        ).frontmostManageableWindowID
    }

    static func visibleWindowZOrder(
        ownerPID: pid_t,
        in windows: [[CFString: Any]]
    ) -> [WindowZOrderEntry] {
        windows.enumerated().compactMap { orderIndex, window in
            guard (window[kCGWindowOwnerPID] as? NSNumber)?.int32Value == ownerPID,
                  let windowNumber = window[kCGWindowNumber] as? NSNumber,
                  let layer = window[kCGWindowLayer] as? NSNumber
            else { return nil }
            let components = window[kCGWindowBounds] as? [String: CGFloat]
            let bounds = CGRect(
                x: components?["X"] ?? 0,
                y: components?["Y"] ?? 0,
                width: components?["Width"] ?? 0,
                height: components?["Height"] ?? 0
            )
            return WindowZOrderEntry(
                orderIndex: orderIndex,
                windowID: CGWindowID(windowNumber.uint32Value),
                layer: layer.intValue,
                alpha: (window[kCGWindowAlpha] as? NSNumber)?.doubleValue ?? 0,
                bounds: bounds,
                title: window[kCGWindowName] as? String ?? ""
            )
        }
    }

    private static func boundedFocusedWindowID(for pid: pid_t) -> CGWindowID? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            app,
            kAXFocusedWindowAttribute as CFString,
            &focusedRef
        ) == .success,
        let focusedRef
        else { return nil }
        let window = focusedRef as! AXUIElement
        AXUIElementSetMessagingTimeout(window, 0.05)
        var windowID: CGWindowID = 0
        guard _AXUIElementGetWindow(window, &windowID) == .success, windowID != 0 else {
            return nil
        }
        return windowID
    }

    public func activateApp(bundleID: String) -> Bool {
        guard let app = findApp(bundleID: bundleID) else { return false }
        return app.activate()
    }

    public func activateApp(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.activate()
    }

    /// `terminate` sends the standard quit request, so an app with unsaved work still gets to
    /// put up its own save prompt.
    public func terminateApp(pid: pid_t) -> Bool {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        return app.terminate()
    }

    public func isAccessibilityEnabled() -> Bool {
        AXIsProcessTrusted()
    }

    // MARK: - Window listing

    /// A window narrower or shorter than this is not a plausible standard window. Matches the
    /// 40px margin macOS always keeps visible via AX position clamping.
    private static let minimumPlausibleWindowDimension: CGFloat = 40

    public func listWindows() -> [WindowInfo] {
        listWindows(scope: nil)
    }

    public func listWindows(ownerPIDs: Set<pid_t>) -> [WindowInfo] {
        listWindows(scope: ownerPIDs)
    }

    public func windowOwnerPID(windowID: CGWindowID) -> pid_t? {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID)
            as? [[CFString: Any]]
        return info?.first { $0[kCGWindowNumber] as? CGWindowID == windowID }?[kCGWindowOwnerPID]
            as? pid_t
    }

    public func listingRefusal(windowID: CGWindowID) -> WindowListingRefusal {
        guard let info = (CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID)
            as? [[CFString: Any]])?.first(where: {
                $0[kCGWindowNumber] as? CGWindowID == windowID
            })
        else { return .absent }
        if let layer = info[kCGWindowLayer] as? Int, layer != 0 { return .nonApplicationLayer }
        if spaceSwitcher?.windowServerVerdicts(among: [windowID]).parented.contains(windowID) == true {
            return .parented
        }
        return .unadmitted
    }

    /// With a scope, Accessibility is asked only of those owners and only their windows are
    /// returned. Every other read here is a window-server read, cheap enough to take whole, and
    /// taking it whole keeps each verdict computed exactly as the full listing computes it.
    private func listWindows(scope: Set<pid_t>?) -> [WindowInfo] {
        let classification = classifyAXWindowIDs(onlyOwnerPIDs: scope)
        let shieldingWindows = Self.currentShieldingWindows()
        let axFullscreens = Self.currentAXCorroboratedFullscreens(
            axWindowIDsByPID: classification.axWindowIDsByPID
        )
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else {
            return []
        }
        let ownerPIDs = Self.cgOwnerPIDs(in: infoList)
        let frontmostPID = NSWorkspace.shared.frontmostApplication.flatMap {
            Self.processIdentifier(for: $0, candidateOwnerPIDs: ownerPIDs)
        }

        let runningApps = resolvedRunningApplications(
            transientFullscreenOwnerPIDs: Set(shieldingWindows.values)
                .union(axFullscreens.values),
            candidateOwnerPIDs: ownerPIDs
        )
        let pidToBundleID: [pid_t: String] = Dictionary(
            runningApps.map { ($0.pid, $0.bundleID) },
            uniquingKeysWith: { first, _ in first }
        )
        let pidToName: [pid_t: String] = Dictionary(
            runningApps.map {
                ($0.pid, $0.application.localizedName ?? $0.bundleID)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let regularPIDs = Set(runningApps.map(\.pid))

        // `kAXWindows` only reports windows on the active Space. This is what lets a window on
        // another desktop resolve to exactly one desktop even though AX has never seen it.
        let windowDesktops = (spaceSwitcher?.windowLocations() ?? [:]).mapValues(\.index)
        let showingDesktop = spaceSwitcher?.currentDesktopIndex()
        let corroboratedPIDs = Self.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: classification.axWindowIDsByPID,
            focusedWindowID: classification.focusedWindowID,
            focusedWindowPID: classification.focusedWindowPID,
            unansweredPIDs: classification.unansweredPIDs,
            windowDesktops: windowDesktops,
            showingDesktop: showingDesktop
        )
        let axNamedWindowIDs = Self.confirmedAXWindowIDs(
            listedByPID: classification.axWindowIDsByPID,
            focusedWindowID: classification.focusedWindowID
        )

        // AX naming a window is the only thing that can overturn a contradiction, so drop
        // those entries first. A momentary misreport then costs one snapshot, not the window.
        mutateContradictions {
            $0.clear(windowIDs: axNamedWindowIDs)
            $0.retainOnly(owners: regularPIDs)
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let consentedOwnWindowIDs = ownWindowLock.withLock { self.consentedOwnWindowIDs }
        let verdicts = spaceSwitcher?.windowServerVerdicts(
            among: infoList.compactMap { $0[kCGWindowNumber] as? CGWindowID }
        ) ?? WindowServerVerdicts()
        let ghostWindowIDs = Self.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: verdicts.orderedOut,
            ownerPIDs: Self.windowOwnerPIDs(in: infoList),
            hiddenPIDs: Set(runningApps.lazy.filter(\.application.isHidden)
                .map(\.pid)),
            hiddenTaggedWindowIDs: verdicts.hiddenByApp,
            axWindowIDsByPID: classification.axWindowIDsByPID,
            windowDesktops: windowDesktops
        )

        var seen = Set<CGWindowID>()
        return infoList.compactMap { dict in
            guard let windowID = dict[kCGWindowNumber] as? CGWindowID,
                  let ownerPID = dict[kCGWindowOwnerPID] as? pid_t,
                  scope?.contains(ownerPID) ?? true,
                  let boundsDict = dict[kCGWindowBounds] as? [String: CGFloat],
                  let bundleID = pidToBundleID[ownerPID]
            else { return nil }
            let isShieldingFullscreen = shieldingWindows[windowID] == ownerPID &&
                frontmostPID == ownerPID
            let isTransientFullscreen = Self.isTransientFullscreenWindow(
                bundleID: bundleID,
                isShielding: isShieldingFullscreen,
                isAXCorroborated: axFullscreens[windowID] == ownerPID
            )

            guard Self.admitsWindow(
                windowID: windowID,
                ownerPID: ownerPID,
                currentPID: currentPID,
                consentedOwnWindowIDs: consentedOwnWindowIDs
            ) else { return nil }

            // A positive AX verdict is a reason to exclude; the absence of one is not — an app
            // still warming up, or a window on a Space that isn't showing, reports neither.
            guard isTransientFullscreen || !classification.untrackable.contains(windowID)
            else { return nil }
            guard seen.insert(windowID).inserted else { return nil }

            let bounds = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )

            // Ahead of the AX branch, because these are the verdicts eviction acts on and an
            // AX-trackable window is no more exempt from them than an AX-unknown one. Refusing
            // them only in the branch below let a parented or degenerate window AX happened to
            // classify be parked and re-admitted from the same snapshot on every pass.
            guard isTransientFullscreen || !Self.evictionVerdictRefusesWindow(
                layer: dict[kCGWindowLayer] as? Int,
                bounds: bounds,
                hasParentWindow: verdicts.parented.contains(windowID),
                isOrderedOutGhost: ghostWindowIDs.contains(windowID)
            ) else { return nil }

            if !classification.trackable.contains(windowID) && !isTransientFullscreen {
                let windowDesktop = windowDesktops[windowID]
                guard Self.isPlausibleUntrackedWindow(
                    layer: dict[kCGWindowLayer] as? Int,
                    isRegularApp: regularPIDs.contains(ownerPID),
                    hasResolvedDesktop: windowDesktop != nil
                ) else { return nil }
                if Self.accessibilityContradictsWindow(
                    isNamedByAX: axNamedWindowIDs.contains(windowID),
                    windowDesktop: windowDesktop,
                    showingDesktop: showingDesktop,
                    appAXAnswerCoversShowingDesktop: corroboratedPIDs.contains(ownerPID)
                ) {
                    mutateContradictions {
                        $0.record(windowID: windowID, owner: ownerPID, bundleID: bundleID)
                    }
                    return nil
                }
                // The verdict was reached on a desktop that may no longer be showing, so
                // without this the heuristic re-admits the window as soon as the user
                // switches away from it.
                let remembered = contradictionLock.withLock {
                    contradictions.refuses(windowID: windowID, owner: ownerPID)
                }
                if remembered { return nil }
            }

            let title = dict[kCGWindowName] as? String ?? ""
            let isOnScreen = dict[kCGWindowIsOnscreen] as? Bool ?? true
            let ownerName = pidToName[ownerPID] ?? bundleID

            return WindowInfo(
                windowID: windowID,
                ownerBundleID: bundleID,
                ownerName: ownerName,
                ownerPID: ownerPID,
                title: title,
                bounds: bounds,
                isOnScreen: isOnScreen,
                isTransientFullscreen: isTransientFullscreen
            )
        }
    }

    /// Whether a verdict that would park an assigned window also refuses an unassigned one.
    ///
    /// The window-server signals here are volunteered about the surface itself, so none of them
    /// depends on Accessibility having classified the window — which is why this applies
    /// to every window rather than only to the ones AX leaves unknown. Admission consulting a
    /// narrower rule than eviction is not a conservative asymmetry, it is a loop: the park
    /// creates a dormant assignment carrying the same window ID, PID and bundle, which is the
    /// strongest recovery match the reconciler has, so the window returns on the same pass and
    /// is parked again on the next. CrossOver window 44254 was parked `disqualified` at
    /// 2026-09-02T14:16:55Z and parked again at 14:23:06Z.
    static func evictionVerdictRefusesWindow(
        layer: Int?,
        bounds: CGRect,
        hasParentWindow: Bool,
        isOrderedOutGhost: Bool
    ) -> Bool {
        hasParentWindow || isOrderedOutGhost || isDisqualifiedWindow(layer: layer, bounds: bounds)
    }

    /// Ordered-out surfaces that no ordinary presentation state explains.
    ///
    /// The window server clears the ordered-in bit for minimizing, for hiding an app, and for
    /// ordering a window out, so the bit alone would delete windows the user still expects to
    /// switch to. Minimizing is filtered at the source, where the tag naming it is readable.
    /// Hiding is asked of AppKit here. A positive per-window hide tag protects a genuine hidden
    /// window, but absence is not a ghost verdict: hidden Music's real AXWindow 17973 has no tag.
    /// If AX identifies another window of the same app on this desktop and omits an untagged
    /// ordered-out candidate, that candidate has both a window-server and AX contradiction.
    ///
    /// A window whose owner is unresolved abstains rather than being refused. Its app's hidden
    /// state cannot be checked, and this predicate carries an eviction verdict.
    ///
    /// The hide tag is consulted before AppKit's hidden state. The window server sets it as it
    /// orders the window out, while AppKit's answer updates only as Debut's main run loop turns,
    /// so an order-out read in between would otherwise refuse every window of an app being hidden.
    static func orderedOutGhostWindowIDs(
        orderedOutWindowIDs: Set<CGWindowID>,
        ownerPIDs: [CGWindowID: pid_t],
        hiddenPIDs: Set<pid_t>,
        hiddenTaggedWindowIDs: Set<CGWindowID> = [],
        axWindowIDsByPID: [pid_t: Set<CGWindowID>] = [:],
        windowDesktops: [CGWindowID: Int] = [:]
    ) -> Set<CGWindowID> {
        orderedOutWindowIDs.filter { windowID in
            guard let ownerPID = ownerPIDs[windowID],
                  !hiddenTaggedWindowIDs.contains(windowID)
            else { return false }
            guard hiddenPIDs.contains(ownerPID) else { return true }
            if axWindowIDsByPID[ownerPID]?.contains(windowID) == true { return false }
            guard let desktop = windowDesktops[windowID] else { return false }
            return axWindowIDsByPID[ownerPID]?.contains {
                windowDesktops[$0] == desktop
            } == true
        }
    }

    /// Whether a window AX has not classified either way still looks like a standard window,
    /// judged purely from Core Graphics signals: on the normal window layer, owned by a regular
    /// (non-background) app, and resolvable to exactly one desktop rather than absent from the
    /// window server's Space bookkeeping.
    ///
    /// Size and parentage are deliberately not repeated here — they are eviction verdicts, so
    /// `evictionVerdictRefusesWindow` has already refused on them for every window rather than
    /// only the AX-unknown ones. Layer stays because the two disagree about an absent one: no
    /// layer at all is missing evidence, which may refuse admission but must never evict.
    static func isPlausibleUntrackedWindow(
        layer: Int?,
        isRegularApp: Bool,
        hasResolvedDesktop: Bool
    ) -> Bool {
        layer == 0 && isRegularApp && hasResolvedDesktop
    }

    /// Whether Accessibility's silence about a window is a verdict rather than a blind spot.
    ///
    /// `kAXWindows` cannot see other desktops, which is why silence normally proves nothing and
    /// the Core Graphics heuristic exists at all. But when the window's own desktop is the one
    /// showing, and AX is demonstrably answering for its app, silence becomes a positive claim:
    /// AX enumerated that process and did not list this window. Measured across four desktops,
    /// 22 of 23 CG-plausible windows were named by AX on their own desktop; the one that was
    /// not is Chrome's dismissed omnibox popup.
    ///
    /// `appAXAnswerCoversShowingDesktop` is load-bearing rather than defensive. An app AX
    /// returns nothing for looks identical to an app with no real windows, and an app whose
    /// answer still describes the desktop being left looks identical to one that saw this
    /// desktop and declined — either would refuse real windows wholesale.
    static func accessibilityContradictsWindow(
        isNamedByAX: Bool = false,
        windowDesktop: Int?,
        showingDesktop: Int?,
        appAXAnswerCoversShowingDesktop: Bool
    ) -> Bool {
        guard !isNamedByAX,
              appAXAnswerCoversShowingDesktop,
              let windowDesktop,
              let showingDesktop
        else { return false }
        return windowDesktop == showingDesktop
    }

    /// Apps whose Accessibility answer demonstrably describes the desktop now showing, because
    /// either `kAXWindows` or the direct `kAXFocusedWindow` answer names a window there.
    ///
    /// Debut samples on the space-change notification, when the window server has already
    /// switched and AX has not. Without the desktop check, the transition into a desktop reads
    /// AX's account of the desktop being left as silence about the one arriving. Dia adds the
    /// inverse wrinkle: its list can omit the focused browser window even while the direct
    /// focused-window attribute names it, so ignoring that answer admits its transient surfaces.
    static func appPIDsWhoseAXAnswerCoversShowingDesktop(
        axWindowIDsByPID: [pid_t: Set<CGWindowID>],
        focusedWindowID: CGWindowID? = nil,
        focusedWindowPID: pid_t? = nil,
        unansweredPIDs: Set<pid_t> = [],
        windowDesktops: [CGWindowID: Int],
        showingDesktop: Int?
    ) -> Set<pid_t> {
        guard let showingDesktop else { return [] }
        var confirmedWindowIDsByPID = axWindowIDsByPID
        if let focusedWindowID, let focusedWindowPID {
            confirmedWindowIDsByPID[focusedWindowPID, default: []].insert(focusedWindowID)
        }
        // A read that timed out is a partial answer, and whatever part did arrive still names
        // windows. Coverage is a claim about everything the app has here, so it abstains.
        return Set(confirmedWindowIDsByPID.compactMap { pid, windowIDs in
            !unansweredPIDs.contains(pid) &&
                windowIDs.contains { windowDesktops[$0] == showingDesktop } ? pid : nil
        })
    }

    /// `kAXWindows` is allowed to return a partial presentation snapshot, but
    /// `kAXFocusedWindow` is a direct positive statement about one window. Dia has been
    /// observed omitting its focused browser window from the former while returning it from
    /// the latter, so both answers must clear or prevent an AX contradiction.
    static func confirmedAXWindowIDs(
        listedByPID: [pid_t: Set<CGWindowID>],
        focusedWindowID: CGWindowID?
    ) -> Set<CGWindowID> {
        var confirmed = listedByPID.values.reduce(into: Set<CGWindowID>()) {
            $0.formUnion($1)
        }
        if let focusedWindowID {
            confirmed.insert(focusedWindowID)
        }
        return confirmed
    }

    /// Core Graphics signals that positively contradict a window being user-manageable.
    /// Deliberately not the inverse of `isPlausibleUntrackedWindow`: admission may refuse a
    /// window on ambiguous evidence, but eviction may not act on it. A window macOS places on
    /// no single desktop is unadmittable and yet perfectly real — that is what an all-Spaces
    /// or fullscreen window looks like — so only layer and size, which cannot be true of a
    /// window the user can manage, are grounds for parking one that is already assigned.
    static func isDisqualifiedWindow(layer: Int?, bounds: CGRect) -> Bool {
        disqualification(layer: layer, bounds: bounds) != nil
    }

    static func disqualification(layer: Int?, bounds: CGRect) -> WindowDisqualification? {
        guard let layer else { return nil }
        if layer != 0 { return .nonApplicationLayer }
        if bounds.width < minimumPlausibleWindowDimension { return .smallWidth }
        if bounds.height < minimumPlausibleWindowDimension { return .smallHeight }
        return nil
    }

    /// Assigned windows Accessibility now contradicts. Only windows on the desktop currently
    /// showing can appear here, so this necessarily says nothing about the rest.
    public func listAXContradictedWindowIDs() -> Set<CGWindowID> {
        guard let showingDesktop = spaceSwitcher?.currentDesktopIndex() else { return [] }
        let classification = classifyAXWindowIDs()
        let windowDesktops = (spaceSwitcher?.windowLocations() ?? [:]).mapValues(\.index)
        let corroboratedPIDs = Self.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: classification.axWindowIDsByPID,
            focusedWindowID: classification.focusedWindowID,
            focusedWindowPID: classification.focusedWindowPID,
            unansweredPIDs: classification.unansweredPIDs,
            windowDesktops: windowDesktops,
            showingDesktop: showingDesktop
        )
        let axNamedWindowIDs = Self.confirmedAXWindowIDs(
            listedByPID: classification.axWindowIDsByPID,
            focusedWindowID: classification.focusedWindowID
        )
        mutateContradictions { $0.clear(windowIDs: axNamedWindowIDs) }

        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[CFString: Any]]
        else { return [] }

        let pidToBundleID: [pid_t: String] = Dictionary(
            resolvedRunningApplications().map {
                ($0.pid, $0.bundleID)
            },
            uniquingKeysWith: { first, _ in first }
        )

        var contradicted = Set<CGWindowID>()
        for dict in infoList {
            guard let windowID = dict[kCGWindowNumber] as? CGWindowID,
                  let ownerPID = dict[kCGWindowOwnerPID] as? pid_t,
                  let bundleID = pidToBundleID[ownerPID],
                  !classification.trackable.contains(windowID),
                  Self.accessibilityContradictsWindow(
                      isNamedByAX: axNamedWindowIDs.contains(windowID),
                      windowDesktop: windowDesktops[windowID],
                      showingDesktop: showingDesktop,
                      appAXAnswerCoversShowingDesktop: corroboratedPIDs.contains(ownerPID)
                  )
            else { continue }
            contradicted.insert(windowID)
            mutateContradictions {
                $0.record(windowID: windowID, owner: ownerPID, bundleID: bundleID)
            }
        }
        // Assignments made on another desktop have to be reclaimed too, and the evidence that
        // condemned them is only visible from the desktop that produced it.
        return contradicted.union(contradictionLock.withLock { contradictions.windowIDs })
    }

    /// Windows Core Graphics now contradicts, and why. Absence is not a claim that a window
    /// is fine, only that nothing disproves it.
    public func listDisqualifiedWindows() -> [CGWindowID: WindowDisqualification] {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[CFString: Any]]
        else { return [:] }

        var disqualified: [CGWindowID: WindowDisqualification] = [:]
        for dict in infoList {
            guard let windowID = dict[kCGWindowNumber] as? CGWindowID,
                  let boundsDict = dict[kCGWindowBounds] as? [String: CGFloat]
            else { continue }
            let bounds = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )
            disqualified[windowID] = Self.disqualification(
                layer: dict[kCGWindowLayer] as? Int,
                bounds: bounds
            )
        }
        return disqualified
    }

    /// Assigned windows the window server itself contradicts.
    ///
    /// A dismissed sheet or popup keeps a layer-0 surface on a resolved desktop for as long as
    /// its app runs, so the Core Graphics and Accessibility channels both miss it: nothing about
    /// it degrades, and AX can only contradict it while its own desktop is showing. Parentage and
    /// the ordered-in bit are positive statements readable from any desktop, which is what closes
    /// that gap. Chrome's dismissed omnibox popup carries no parent, so it needs the second one.
    public func listWindowServerVerdicts() -> WindowServerVerdicts {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID)
            as? [[CFString: Any]]
        else { return WindowServerVerdicts() }
        let verdicts = spaceSwitcher?.windowServerVerdicts(
            among: infoList.compactMap { $0[kCGWindowNumber] as? CGWindowID }
        ) ?? WindowServerVerdicts()
        let hiddenPIDs = Set(resolvedRunningApplications(
            transientFullscreenOwnerPIDs: [],
            candidateOwnerPIDs: Self.cgOwnerPIDs(in: infoList)
        ).filter(\.application.isHidden).map(\.pid))
        let ownerPIDs = Self.windowOwnerPIDs(in: infoList)
        let hasAmbiguousHiddenWindow = verdicts.orderedOut
            .subtracting(verdicts.hiddenByApp)
            .contains { ownerPIDs[$0].map(hiddenPIDs.contains) == true }
        // Most passes have no hidden, untagged candidate. Keep the extra AX and desktop reads
        // off that path; they are only needed to distinguish a real hidden window from a popup.
        let axWindowIDsByPID = hasAmbiguousHiddenWindow
            ? classifyAXWindowIDs().axWindowIDsByPID : [:]
        let windowDesktops = hasAmbiguousHiddenWindow
            ? (spaceSwitcher?.windowLocations() ?? [:]).mapValues(\.index) : [:]
        return WindowServerVerdicts(
            parented: verdicts.parented,
            orderedOut: Self.orderedOutGhostWindowIDs(
                orderedOutWindowIDs: verdicts.orderedOut,
                ownerPIDs: ownerPIDs,
                hiddenPIDs: hiddenPIDs,
                hiddenTaggedWindowIDs: verdicts.hiddenByApp,
                axWindowIDsByPID: axWindowIDsByPID,
                windowDesktops: windowDesktops
            )
        )
    }

    /// Which process owns each listed window, as Core Graphics reports it. Both ghost readings
    /// need it, and neither can fall back to the Accessibility element: the whole point of the
    /// ordered-in bit is that it answers for windows AX cannot reach.
    static func windowOwnerPIDs(in infoList: [[CFString: Any]]) -> [CGWindowID: pid_t] {
        var owners: [CGWindowID: pid_t] = [:]
        for dict in infoList {
            guard let windowID = dict[kCGWindowNumber] as? CGWindowID,
                  let ownerPID = dict[kCGWindowOwnerPID] as? pid_t
            else { continue }
            owners[windowID] = ownerPID
        }
        return owners
    }

    /// Returns window IDs that AX explicitly identifies as modal or auxiliary UI
    /// rather than user-manageable standard or non-modal dialog windows. This is
    /// separate from an omitted AX result, which may only mean that an app returned
    /// a partial snapshot.
    public func listUntrackableWindowIDs() -> Set<CGWindowID> {
        classifyAXWindowIDs().untrackable
    }

    /// Returns the unfiltered Core Graphics window IDs. Unlike the AX-filtered
    /// metadata list, this is suitable for confirming that a saved ID no longer
    /// exists. Nil means the system snapshot failed and must not drive removal.
    public func listAllWindowIDs() -> Set<CGWindowID>? {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else {
            return nil
        }
        return Set(infoList.compactMap { $0[kCGWindowNumber] as? CGWindowID })
    }

    public func listAllWindowOwnerPIDs() -> [CGWindowID: pid_t]? {
        let options: CGWindowListOption = [.optionAll, .excludeDesktopElements]
        guard let infoList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] else {
            return nil
        }
        var owners: [CGWindowID: pid_t] = [:]
        for info in infoList {
            guard let windowID = info[kCGWindowNumber] as? CGWindowID,
                  let ownerPID = info[kCGWindowOwnerPID] as? pid_t
            else { continue }
            owners[windowID] = ownerPID
        }
        return owners
    }

    static func isTrackableAXWindow(role: String, subrole: String, isModal: Bool) -> Bool {
        role == kAXWindowRole as String &&
            (subrole == kAXStandardWindowSubrole as String ||
                subrole == kAXDialogSubrole as String) &&
            !isModal
    }

    /// A bundleless foreground process may still be code owned by a running host app. Wine
    /// child executables launched by CrossOver are the measured case: Launch Services reports
    /// no bundle ID, while their signature identifier is
    /// `com.codeweavers.CrossOver.wineloader`. Require a whole identifier component and pick
    /// the longest running match so a broad vendor prefix cannot steal a more specific host.
    static func hostBundleID(
        forSigningIdentifier signingIdentifier: String?,
        among runningBundleIDs: some Sequence<String>
    ) -> String? {
        guard let signingIdentifier, !signingIdentifier.isEmpty else { return nil }
        return runningBundleIDs
            .filter {
                signingIdentifier == $0 || signingIdentifier.hasPrefix($0 + ".")
            }
            .max { $0.count < $1.count }
    }

    /// Whether Accessibility positively identifies auxiliary UI. `AXUnknown` is not such an
    /// identification: several apps use it for real borderless viewer windows, so those must
    /// fall through to the same Core Graphics and SkyLight checks as an AX-unnamed window.
    static func isPositivelyUntrackableAXWindow(
        role: String,
        subrole: String,
        isModal: Bool
    ) -> Bool {
        guard role == kAXWindowRole as String else { return true }
        guard !isModal else { return true }
        guard subrole != kAXUnknownSubrole as String else { return false }
        return !isTrackableAXWindow(role: role, subrole: subrole, isModal: isModal)
    }

    typealias AXClassification = (
        trackable: Set<CGWindowID>,
        untrackable: Set<CGWindowID>,
        axWindowIDsByPID: [pid_t: Set<CGWindowID>],
        focusedWindowID: CGWindowID?,
        focusedWindowPID: pid_t?,
        unansweredPIDs: Set<pid_t>
    )

    /// The classification a shared pass has taken so far. Held per thread, so only the caller
    /// that opened the pass reuses it; a sweep on another queue still asks the apps itself.
    private final class SharedSweep {
        var classification: AXClassification?
    }

    private var sharedSweepKey: String {
        "com.thomplth.Debut.sharedAccessibilitySweep.\(ObjectIdentifier(self).hashValue)"
    }

    public func withSharedAccessibilitySweep<T>(_ body: () -> T) -> T {
        let threadStorage = Thread.current.threadDictionary
        guard threadStorage[sharedSweepKey] == nil else { return body() }
        threadStorage[sharedSweepKey] = SharedSweep()
        defer { threadStorage.removeObject(forKey: sharedSweepKey) }
        return body()
    }

    private func classifyAXWindowIDs(onlyOwnerPIDs: Set<pid_t>? = nil) -> AXClassification {
        guard onlyOwnerPIDs == nil,
              let pass = Thread.current.threadDictionary[sharedSweepKey] as? SharedSweep
        else { return sweepAXWindowIDs(onlyOwnerPIDs: onlyOwnerPIDs) }
        if let classification = pass.classification { return classification }
        let classification = sweepAXWindowIDs(onlyOwnerPIDs: nil)
        pass.classification = classification
        return classification
    }

    private func sweepAXWindowIDs(onlyOwnerPIDs: Set<pid_t>?) -> AXClassification {
        var trackable = Set<CGWindowID>()
        var untrackable = Set<CGWindowID>()
        var axWindowIDsByPID: [pid_t: Set<CGWindowID>] = [:]
        // AppKit answers Debut's own AX on the main thread, so asking from a background queue
        // waits on main, and hung the app outright in KHA-856. Off main, Debut's windows stay
        // AX-unknown, which admits nothing new and refuses nothing.
        if onlyOwnerPIDs == nil { onFullAccessibilitySweep?() }
        let ownPIDToSkip = Thread.isMainThread ? nil : ProcessInfo.processInfo.processIdentifier
        let runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular &&
                $0.processIdentifier != ownPIDToSkip &&
                (onlyOwnerPIDs == nil || onlyOwnerPIDs?.contains($0.processIdentifier) == true) }

        let ownerPIDs = runningApps.contains(where: { $0.processIdentifier <= 0 })
            ? Self.cgOwnerPIDs() : []

        var unansweredApps: [pid_t: String] = [:]
        for app in runningApps {
            guard let pid = Self.processIdentifier(for: app, candidateOwnerPIDs: ownerPIDs) else {
                continue
            }
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, Self.sweepReadTimeout)
            var timedOut = false
            guard let axWindows = sweepAttribute(
                kAXWindowsAttribute,
                of: axApp,
                timedOut: &timedOut
            ) as? [AXUIElement] else {
                if timedOut { unansweredApps[pid] = app.bundleIdentifier ?? "\(pid)" }
                continue
            }

            var appWindowIDs = Set<CGWindowID>()
            var appTrackable = Set<CGWindowID>()
            var appUntrackable = Set<CGWindowID>()
            for axWindow in axWindows {
                AXUIElementSetMessagingTimeout(axWindow, Self.sweepReadTimeout)
                let role = sweepAttribute(kAXRoleAttribute, of: axWindow, timedOut: &timedOut)
                let subrole = sweepAttribute(kAXSubroleAttribute, of: axWindow, timedOut: &timedOut)
                guard !timedOut else { break }
                guard let role = role as? String, let subrole = subrole as? String else { continue }

                var cgWindowID: CGWindowID = 0
                let windowResult = _AXUIElementGetWindow(axWindow, &cgWindowID)
                if windowResult == .cannotComplete {
                    timedOut = true
                    break
                }
                guard windowResult == .success, cgWindowID != 0 else { continue }

                let modal = sweepAttribute(kAXModalAttribute, of: axWindow, timedOut: &timedOut)
                guard !timedOut else { break }
                appWindowIDs.insert(cgWindowID)
                let isModal = modal as? Bool ?? false
                if Self.isTrackableAXWindow(role: role, subrole: subrole, isModal: isModal) {
                    appTrackable.insert(cgWindowID)
                } else if Self.isPositivelyUntrackableAXWindow(
                    role: role,
                    subrole: subrole,
                    isModal: isModal
                ) {
                    appUntrackable.insert(cgWindowID)
                }
            }
            // Half an answer is kept as none: the app stays AX-unknown for this pass, so its
            // silence about a window can neither refuse nor evict it.
            guard !timedOut else {
                unansweredApps[pid] = app.bundleIdentifier ?? "\(pid)"
                continue
            }
            if !appWindowIDs.isEmpty {
                axWindowIDsByPID[pid, default: []].formUnion(appWindowIDs)
            }
            trackable.formUnion(appTrackable)
            untrackable.formUnion(appUntrackable)
        }
        if !unansweredApps.isEmpty {
            DiagnosticReporter.shared.report("ax_sweep_unanswered", details: [
                "bundleIDs": unansweredApps.values.sorted().joined(separator: ","),
                "timeoutMilliseconds": String(format: "%.0f", Self.sweepReadTimeout * 1000),
            ])
        }
        let focusedWindowID: CGWindowID?
        let focusedWindowPID: pid_t?
        // A scoped sweep that includes the frontmost app reads its focused window too, so the
        // owner's AX answer corroborates its showing desktop exactly as in a full sweep.
        if let frontmost = NSWorkspace.shared.frontmostApplication,
           let pid = Self.processIdentifier(for: frontmost, candidateOwnerPIDs: ownerPIDs),
           pid != ownPIDToSkip,
           onlyOwnerPIDs?.contains(pid) ?? true {
            focusedWindowID = self.focusedWindowID(for: pid)
            focusedWindowPID = focusedWindowID == nil ? nil : pid
        } else {
            focusedWindowID = nil
            focusedWindowPID = nil
        }
        return (
            trackable,
            untrackable,
            axWindowIDsByPID,
            focusedWindowID,
            focusedWindowPID,
            Set(unansweredApps.keys)
        )
    }

    private func focusedWindowID(for pid: pid_t) -> CGWindowID? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Self.sweepReadTimeout)
        var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            app,
            kAXFocusedWindowAttribute as CFString,
            &focusedRef
        ) == .success,
        let focusedRef
        else { return nil }

        var windowID: CGWindowID = 0
        guard _AXUIElementGetWindow((focusedRef as! AXUIElement), &windowID) == .success,
              windowID != 0
        else { return nil }
        return windowID
    }

    /// Bounds each read in the window sweep. macOS waits about six seconds by default, per
    /// attribute, so one app that has stopped answering held its caller for seconds at a time.
    /// Healthy apps answer well inside this even while activating: the slowest measured was
    /// Codex at 577ms for a raise (KHA-856).
    static let sweepReadTimeout: Float = 1

    /// A read that reports whether it timed out, which `stringAttribute` cannot: a timeout
    /// means the app did not answer, not that it has nothing to say.
    private func sweepAttribute(
        _ attribute: String,
        of element: AXUIElement,
        timedOut: inout Bool
    ) -> CFTypeRef? {
        var value: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        if result == .cannotComplete { timedOut = true }
        return result == .success ? value : nil
    }

    private func stringAttribute(_ attribute: String, of element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func boolAttribute(_ attribute: String, of element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else {
            return nil
        }
        return value as? Bool
    }

    /// An ordinary app supplies its bundle ID directly. A bundleless hosted child inherits a
    /// running host identity when its signing identifier is namespaced beneath that host.
    /// A bundleless fullscreen process instead gets a process-scoped identity for this run.
    static func resolvedBundleID(
        directBundleID: String?,
        signingIdentifier: String?,
        runningBundleIDs: Set<String>,
        ownerPID: pid_t,
        ownsTransientFullscreenWindow: Bool
    ) -> String? {
        directBundleID ?? hostBundleID(
            forSigningIdentifier: signingIdentifier,
            among: runningBundleIDs
        ) ?? (ownsTransientFullscreenWindow ? TransientWindowIdentity.bundleID(for: ownerPID) : nil)
    }

    static func isTransientFullscreenWindow(
        bundleID: String,
        isShielding: Bool,
        isAXCorroborated: Bool
    ) -> Bool {
        TransientWindowIdentity.isTransient(bundleID) &&
            (isShielding || isAXCorroborated)
    }

    private static func currentShieldingWindows() -> [CGWindowID: pid_t] {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        let shieldingLevel = Int(CGShieldingWindowLevel())
        return Dictionary(uniqueKeysWithValues: windows.compactMap { window in
            guard let windowID = window[kCGWindowNumber] as? CGWindowID,
                  let ownerPID = window[kCGWindowOwnerPID] as? pid_t,
                  let layer = window[kCGWindowLayer] as? Int,
                  layer == shieldingLevel
            else { return nil }
            return (windowID, ownerPID)
        })
    }

    /// Some display-capturing games expose their surface at layer zero while another app is
    /// active. AX names the same window ID, but its unknown subrole and missing SkyLight desktop
    /// otherwise leave it without an identity or placement. Require a visible, display-sized
    /// surface and AX agreement before assigning a bundleless process a transient identity.
    static func isAXCorroboratedFullscreenWindow(
        layer: Int?,
        bounds: CGRect,
        isOnScreen: Bool,
        axNamesWindow: Bool,
        displayBounds: [CGRect]
    ) -> Bool {
        guard layer == 0, isOnScreen, axNamesWindow else { return false }
        return displayBounds.contains { display in
            guard display.width > 0, display.height > 0,
                  abs(bounds.width - display.width) <= display.width * 0.05,
                  abs(bounds.height - display.height) <= display.height * 0.05
            else { return false }
            let intersection = bounds.intersection(display)
            return !intersection.isNull &&
                intersection.width * intersection.height >=
                    display.width * display.height * 0.95
        }
    }

    private static func currentAXCorroboratedFullscreens(
        axWindowIDsByPID: [pid_t: Set<CGWindowID>]
    ) -> [CGWindowID: pid_t] {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success,
              displayCount > 0 else { return [:] }
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displayIDs, &displayCount) == .success
        else { return [:] }
        let displayBounds = displayIDs.prefix(Int(displayCount)).map(CGDisplayBounds)
        return Dictionary(uniqueKeysWithValues: windows.compactMap { window in
            guard let windowID = window[kCGWindowNumber] as? CGWindowID,
                  let ownerPID = window[kCGWindowOwnerPID] as? pid_t,
                  let boundsDict = window[kCGWindowBounds] as? [String: CGFloat]
            else { return nil }
            let bounds = CGRect(
                x: boundsDict["X"] ?? 0,
                y: boundsDict["Y"] ?? 0,
                width: boundsDict["Width"] ?? 0,
                height: boundsDict["Height"] ?? 0
            )
            guard isAXCorroboratedFullscreenWindow(
                layer: window[kCGWindowLayer] as? Int,
                bounds: bounds,
                isOnScreen: window[kCGWindowIsOnscreen] as? Bool ?? false,
                axNamesWindow: axWindowIDsByPID[ownerPID]?.contains(windowID) == true,
                displayBounds: displayBounds
            ) else { return nil }
            return (windowID, ownerPID)
        })
    }

    private func resolvedRunningApplications(
        transientFullscreenOwnerPIDs: Set<pid_t>? = nil,
        candidateOwnerPIDs: Set<pid_t>? = nil
    ) -> [ResolvedRunningApplication] {
        let applications = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular
        }
        let directBundleIDs = Set(applications.compactMap(\.bundleIdentifier))
        let bundlelessPIDs = Set(applications.filter { $0.bundleIdentifier == nil }
            .map(\.processIdentifier))
        let transientFullscreenOwnerPIDs = transientFullscreenOwnerPIDs ??
            Set(Self.currentShieldingWindows().values).union(
                bundlelessPIDs.isEmpty ? Set<pid_t>() : Set(Self.currentAXCorroboratedFullscreens(
                    axWindowIDsByPID: classifyAXWindowIDs(
                        onlyOwnerPIDs: bundlelessPIDs
                    ).axWindowIDsByPID
                ).values)
            )
        let ownerPIDs = candidateOwnerPIDs ?? (
            applications.contains(where: { $0.processIdentifier <= 0 }) ? Self.cgOwnerPIDs() : []
        )
        return applications.compactMap { application in
            guard let pid = Self.processIdentifier(
                for: application, candidateOwnerPIDs: ownerPIDs
            ) else { return nil }
            let directBundleID = application.bundleIdentifier
            let bundleID = Self.resolvedBundleID(
                directBundleID: directBundleID,
                signingIdentifier: directBundleID == nil
                    ? Self.signingIdentifier(of: application) : nil,
                runningBundleIDs: directBundleIDs,
                ownerPID: pid,
                ownsTransientFullscreenWindow: transientFullscreenOwnerPIDs.contains(
                    pid
                )
            )
            guard let bundleID else { return nil }
            return ResolvedRunningApplication(application: application, bundleID: bundleID, pid: pid)
        }
    }

    /// Launch Services can report -1 after a launcher script execs its app binary in place.
    /// The window server still names the real owner PID. Accept it only when looking that PID
    /// up yields this exact running application; a shared bundle ID is not sufficient.
    static func canonicalPID(
        reportedPID: pid_t,
        candidateOwnerPIDs: Set<pid_t>,
        matchesApplication: (pid_t) -> Bool
    ) -> pid_t? {
        if reportedPID > 0 { return reportedPID }
        let matches = candidateOwnerPIDs.filter { $0 > 0 && matchesApplication($0) }
        return matches.count == 1 ? matches.first : nil
    }

    private static func processIdentifier(
        for application: NSRunningApplication,
        candidateOwnerPIDs: Set<pid_t>
    ) -> pid_t? {
        canonicalPID(
            reportedPID: application.processIdentifier,
            candidateOwnerPIDs: candidateOwnerPIDs
        ) { pid in
            NSRunningApplication(processIdentifier: pid)?.isEqual(application) == true
        }
    }

    private static func cgOwnerPIDs(in windows: [[CFString: Any]]) -> Set<pid_t> {
        Set(windows.compactMap { $0[kCGWindowOwnerPID] as? pid_t })
    }

    private static func cgOwnerPIDs() -> Set<pid_t> {
        let windows = CGWindowListCopyWindowInfo(
            [.optionAll, .excludeDesktopElements], kCGNullWindowID
        ) as? [[CFString: Any]] ?? []
        return cgOwnerPIDs(in: windows)
    }

    private static func signingIdentifier(of application: NSRunningApplication) -> String? {
        guard let executableURL = application.executableURL else { return nil }
        var staticCode: SecStaticCode?
        guard SecStaticCodeCreateWithPath(executableURL as CFURL, [], &staticCode) == errSecSuccess,
              let staticCode
        else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess,
        let dictionary = information as? [CFString: Any]
        else { return nil }
        return dictionary[kSecCodeInfoIdentifier] as? String
    }

    // MARK: - Window capture

    public func captureWindowImages(
        windowIDs: [CGWindowID],
        budget: PreviewCaptureBudget,
        onEnumerated: @escaping @Sendable ([CGWindowID]) -> Void,
        onCapture: @escaping @Sendable (WindowImageCapture) -> Void
    ) async {
        await captureWindowImages(
            windowIDs: windowIDs,
            windowSizes: [:],
            windowOwnerPIDs: [:],
            budget: budget,
            onEnumerated: onEnumerated,
            onCapture: onCapture
        )
    }

    /// One window at a time, in the order asked: on macOS 27 concurrent captures are slower in
    /// total than serial ones, and the caller orders the batch by urgency (KHA-1080).
    public func captureWindowImages(
        windowIDs: [CGWindowID],
        windowSizes: [CGWindowID: CGSize],
        windowOwnerPIDs: [CGWindowID: pid_t],
        budget: PreviewCaptureBudget,
        onEnumerated: @escaping @Sendable ([CGWindowID]) -> Void,
        onCapture: @escaping @Sendable (WindowImageCapture) -> Void
    ) async {
        guard windowCaptureEnabled, !windowIDs.isEmpty else { return }

        let windows: [SendableCaptureWindow]
        do {
            windows = try await captureHandles.handles(for: windowIDs) { captureWindow in
                guard let expected = windowOwnerPIDs[captureWindow.window.windowID] else { return true }
                return captureWindow.window.owningApplication?.processID == expected
            }
        } catch {
            DiagnosticReporter.shared.report("window_preview_enumeration_failed", details: [
                "error": "\(error)",
                "requestedCount": "\(windowIDs.count)",
            ])
            return
        }
        onEnumerated(windows.map(\.window.windowID))
        // Durable: this is the boundary between finding the windows and capturing them, and a
        // stall on either side is only diagnosable from a log that survived the session.
        DiagnosticReporter.shared.report("window_preview_capture_started", details: [
            "matchedCount": "\(windows.count)",
            "requestedCount": "\(windowIDs.count)",
        ])

        for captureWindow in windows {
            let window = captureWindow.window
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let sizes = PreviewCaptureSize.pixelSizes(
                contentSize: windowSizes[window.windowID] ?? filter.contentRect.size,
                pointPixelScale: CGFloat(filter.pointPixelScale),
                budget: budget
            )
            do {
                let (image, fellBack) = try await PreviewCaptureRoute.capture(
                    filter: filter,
                    width: sizes.captured.width,
                    height: sizes.captured.height
                )
                guard !PreviewCaptureRoute.isPartialFrame(
                    width: image.width,
                    height: image.height,
                    requestedWidth: sizes.captured.width,
                    requestedHeight: sizes.captured.height
                ) else {
                    DiagnosticReporter.shared.report("preview_capture_discarded", details: [
                        "height": "\(image.height)",
                        "reason": "partial_frame",
                        "requestedHeight": "\(sizes.captured.height)",
                        "requestedWidth": "\(sizes.captured.width)",
                        "width": "\(image.width)",
                        "windowID": "\(window.windowID)",
                    ])
                    continue
                }
                // Kept at exactly the drawn pixels, so the card draws it 1:1 rather than
                // through the GPU's linear filter (KHA-1098).
                onCapture(WindowImageCapture(
                    windowID: window.windowID,
                    image: PreviewCaptureSize.downsampled(image, to: sizes.drawn),
                    fellBack: fellBack
                ))
            } catch {
                // A handle can outlive its window; fetch the list again next time.
                await captureHandles.evict(window.windowID)
                DiagnosticReporter.shared.report("window_preview_capture_failed", details: [
                    "error": "\(error)",
                    "windowID": "\(window.windowID)",
                ])
            }
        }
    }

    // MARK: - Window raise

    public func raiseWindow(windowID: CGWindowID) -> Bool {
        resolveWindowElement(for: windowID).map(raiseElement) ?? false
    }

    /// Resolved here, sent from `raiseQueue`: the tracked elements belong to the main queue, but
    /// the message itself waits for the owning app (KHA-856).
    ///
    /// Debut's own windows are the exception. AppKit answers their requests on the main queue, so
    /// one sent from `raiseQueue` while main made an Accessibility call of its own left each
    /// waiting on the other, and the tutorial froze the app. Raised from main, they cost nothing.
    public func raiseWindowDeferred(
        windowID: CGWindowID,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        raiseWindowDeferred(windowID: windowID, thenMakingKey: nil) { raised, _ in
            completion(raised)
        }
    }

    public func raiseWindowDeferred(
        windowID: CGWindowID,
        thenMakingKey request: KeyWindowRequest?,
        completion: @escaping @Sendable (Bool, KeyWindowDelivery?) -> Void
    ) {
        // Post the key click on every switch, even when the app's AXFocusedWindow already names
        // this window. An inactive app names its remembered window there whether or not it will
        // hold the keyboard, and Dia's window answers AXFocused=false even while key, so no AX
        // read proves keyedness. Skipping the click on that evidence left Dia's raised window
        // without keyboard input (KHA-1472).
        let makeKey = makeKeyWindow
        if Self.isOwnWindow(windowID) {
            let raised = raiseWindow(windowID: windowID)
            completion(raised, request.map(makeKey))
            return
        }
        let findElement = deferredElementLookup(for: windowID)
        let raise = raiseElement
        raiseQueue.async {
            let raised = findElement().map(raise) ?? false
            completion(raised, request.map(makeKey))
        }
    }

    public func raiseTrackedWindow(windowID: CGWindowID, waitingAtMost limit: DispatchTimeInterval) -> Bool? {
        guard let axWindow = windowElementResolver?(windowID) else { return false }
        if Self.isOwnWindow(windowID) { return raiseElement(axWindow) }
        let element = UncheckedSendableElement(element: axWindow)
        let raise = raiseElement
        let answer = OSAllocatedUnfairLock<Bool?>(initialState: nil)
        let answered = DispatchSemaphore(value: 0)
        raiseQueue.async {
            let raised = element.element.map(raise)
            answer.withLock { $0 = raised }
            answered.signal()
        }
        _ = answered.wait(timeout: .now() + limit)
        return answer.withLock { $0 }
    }

    /// Presses the window's native close button without terminating its owning app. Apps may not
    /// expose a close button (or may reject the press), so the result is reported to the caller
    /// rather than changing Debut's assignment until lifecycle reconciliation confirms the close.
    public func closeWindow(windowID: CGWindowID) -> Bool {
        resolveWindowElement(for: windowID).map(pressCloseButton) ?? false
    }

    public func closeWindow(windowID: CGWindowID, completion: @escaping @Sendable (Bool) -> Void) {
        if Self.isOwnWindow(windowID) {
            completion(closeWindow(windowID: windowID))
            return
        }
        let findElement = deferredElementLookup(for: windowID)
        let press = pressCloseButton
        // Not `raiseQueue`: it is serial, so an app that never answers its close would hold up
        // raising every other app's window.
        ExternalCallScheduler.shared.schedule(on: .accessibility) {
            completion(findElement().map(press) ?? false)
        }
    }

    private static func pressCloseButton(of window: AXUIElement) -> Bool {
        var closeButtonRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            window,
            kAXCloseButtonAttribute as CFString,
            &closeButtonRef
        ) == .success, let closeButtonRef else { return false }
        let closeButton = closeButtonRef as! AXUIElement
        return AXUIElementPerformAction(closeButton, kAXPressAction as CFString) == .success
    }

    // MARK: - AX-CG bridge

    /// Windows discovered outside the tracking paths have no cached element, so the scan stays
    /// as the fallback rather than the default.
    private func resolveWindowElement(for windowID: CGWindowID) -> AXUIElement? {
        if let resolved = windowElementResolver?(windowID) { return resolved }
        if let scanOverride = elementScanOverride { return scanOverride(windowID) }
        return axWindowElement(for: windowID)
    }

    /// Reads the tracked element now, on the main queue that owns it, and leaves the scan of every
    /// other app to whichever queue runs the lookup.
    private func deferredElementLookup(for windowID: CGWindowID) -> @Sendable () -> AXUIElement? {
        let tracked = windowElementResolver?(windowID)
        let scans = tracked == nil && elementScanOverride == nil
        let known = UncheckedSendableElement(element: tracked ?? elementScanOverride?(windowID))
        return { [weak self] in
            known.element
                ?? (scans ? self?.axWindowElement(for: windowID, excludingOwnProcess: true) : nil)
        }
    }

    private static func isOwnWindow(_ windowID: CGWindowID) -> Bool {
        guard Thread.isMainThread else { return false }
        return MainActor.assumeIsolated {
            NSApplication.shared.window(withWindowNumber: Int(windowID)) != nil
        }
    }

    private func axWindowElement(
        for targetWindowID: CGWindowID,
        excludingOwnProcess: Bool = false
    ) -> AXUIElement? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let runningApps = resolvedRunningApplications()

        for app in runningApps where !(excludingOwnProcess && app.pid == ownPID) {
            let axApp = AXUIElementCreateApplication(app.pid)
            var windowsRef: CFTypeRef?
            let result = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef)
            guard result == .success, let axWindows = windowsRef as? [AXUIElement] else { continue }

            for axWindow in axWindows {
                var cgWindowID: CGWindowID = 0
                let err = _AXUIElementGetWindow(axWindow, &cgWindowID)
                if err == .success && cgWindowID == targetWindowID {
                    return axWindow
                }
            }
        }
        return nil
    }

    private func findApp(bundleID: String) -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }
}

/// AX elements are CF objects that are safe to message from any thread; Swift cannot see that.
private struct UncheckedSendableElement: @unchecked Sendable {
    let element: AXUIElement?
}
