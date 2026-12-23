import Testing
import AppKit
import ApplicationServices
import os
@testable import DebutCore

@Suite("MockWindowService")
struct WindowServiceTests {

    @Test("Window-server PID recovers a launcher whose running app reports minus one")
    func canonicalPIDUsesVerifiedWindowOwner() {
        let matching: Set<pid_t> = [12102]
        #expect(AccessibilityWindowService.canonicalPID(
            reportedPID: -1, candidateOwnerPIDs: [12102, 12118],
            matchesApplication: { matching.contains($0) }
        ) == 12102)
        #expect(AccessibilityWindowService.canonicalPID(
            reportedPID: -1, candidateOwnerPIDs: [12118],
            matchesApplication: { matching.contains($0) }
        ) == nil)
        #expect(AccessibilityWindowService.canonicalPID(
            reportedPID: -1, candidateOwnerPIDs: [12102, 12103],
            matchesApplication: { _ in true }
        ) == nil)
        #expect(AccessibilityWindowService.canonicalPID(
            reportedPID: 42, candidateOwnerPIDs: [12102],
            matchesApplication: { _ in true }
        ) == 42)
    }

    @Test("Non-modal AX standard and dialog windows are trackable")
    func classifiesTrackableAXWindows() {
        #expect(AccessibilityWindowService.isTrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: false
        ))
        #expect(AccessibilityWindowService.isTrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))
        #expect(!AccessibilityWindowService.isTrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXUnknownSubrole as String,
            isModal: false
        ))
        #expect(!AccessibilityWindowService.isTrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: true
        ))
        #expect(!AccessibilityWindowService.isTrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: true
        ))
    }

    // Phoenix Slides exposes its borderless image viewer as a 2560x1440 layer-0 window on
    // exactly one desktop, but AX reports AXUnknown for its subrole. "Unknown" is the absence
    // of a classification, not positive evidence that the viewer is auxiliary UI; treating it
    // as untrackable made the real Stage 1 window dormant as `ax_contradicted`.
    @Test("Only a positive AX verdict makes a window untrackable")
    func unknownAXSubroleIsInconclusive() {
        #expect(!AccessibilityWindowService.isPositivelyUntrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXUnknownSubrole as String,
            isModal: false
        ))
        #expect(!AccessibilityWindowService.isPositivelyUntrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXDialogSubrole as String,
            isModal: false
        ))
        #expect(AccessibilityWindowService.isPositivelyUntrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXFloatingWindowSubrole as String,
            isModal: false
        ))
        #expect(AccessibilityWindowService.isPositivelyUntrackableAXWindow(
            role: kAXWindowRole as String,
            subrole: kAXStandardWindowSubrole as String,
            isModal: true
        ))
        #expect(AccessibilityWindowService.isPositivelyUntrackableAXWindow(
            role: kAXButtonRole as String,
            subrole: kAXUnknownSubrole as String,
            isModal: false
        ))
    }

    // CrossOver's Wine child is a foreground Launch Services application with no bundle ID.
    // Its executable is nevertheless signed as `com.codeweavers.CrossOver.wineloader`, which
    // names the running CrossOver bundle that owns the child closely enough to give the
    // window a stable identity without admitting arbitrary bundleless processes.
    @Test("A bundleless signed child resolves to its running host application")
    func signedChildResolvesToRunningHost() {
        #expect(AccessibilityWindowService.hostBundleID(
            forSigningIdentifier: "com.codeweavers.CrossOver.wineloader",
            among: ["com.codeweavers.CrossOver", "com.codeweavers"]
        ) == "com.codeweavers.CrossOver")
        #expect(AccessibilityWindowService.hostBundleID(
            forSigningIdentifier: "com.codeweavers.CrossOver",
            among: ["com.codeweavers.CrossOver"]
        ) == "com.codeweavers.CrossOver")
        #expect(AccessibilityWindowService.hostBundleID(
            forSigningIdentifier: "com.codeweavers.CrossOverHelper",
            among: ["com.codeweavers.CrossOver"]
        ) == nil)
        #expect(AccessibilityWindowService.hostBundleID(
            forSigningIdentifier: "org.winehq.wine",
            among: ["com.codeweavers.CrossOver"]
        ) == nil)
        #expect(AccessibilityWindowService.hostBundleID(
            forSigningIdentifier: nil,
            among: ["com.codeweavers.CrossOver"]
        ) == nil)
    }

    @Test("A shielding window can use a process-scoped identity without admitting ordinary Python windows")
    func bundlelessShieldingIdentity() {
        let first = AccessibilityWindowService.resolvedBundleID(
            directBundleID: nil, signingIdentifier: nil, runningBundleIDs: [],
            ownerPID: 42, ownsTransientFullscreenWindow: true
        )
        let second = AccessibilityWindowService.resolvedBundleID(
            directBundleID: nil, signingIdentifier: nil, runningBundleIDs: [],
            ownerPID: 43, ownsTransientFullscreenWindow: true
        )
        #expect(first != nil)
        #expect(first != second)
        #expect(TransientWindowIdentity.isTransient(first ?? ""))
        #expect(AccessibilityWindowService.resolvedBundleID(
            directBundleID: nil, signingIdentifier: nil, runningBundleIDs: [],
            ownerPID: 42, ownsTransientFullscreenWindow: false
        ) == nil)
    }

    @Test("An AX-named display-sized window qualifies for transient admission")
    func bundlelessDisplaySizedIdentity() {
        let display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
        #expect(AccessibilityWindowService.isAXCorroboratedFullscreenWindow(
            layer: 0, bounds: display, isOnScreen: true,
            axNamesWindow: true, displayBounds: [display]
        ))
        #expect(!AccessibilityWindowService.isAXCorroboratedFullscreenWindow(
            layer: 0, bounds: display, isOnScreen: true,
            axNamesWindow: false, displayBounds: [display]
        ))
        #expect(!AccessibilityWindowService.isAXCorroboratedFullscreenWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 1000, height: 700),
            isOnScreen: true, axNamesWindow: true, displayBounds: [display]
        ))
        #expect(!AccessibilityWindowService.isAXCorroboratedFullscreenWindow(
            layer: 0, bounds: display, isOnScreen: false,
            axNamesWindow: true, displayBounds: [display]
        ))
    }

    @Test("Only process-scoped fullscreen windows bypass normal admission")
    func transientFullscreenAdmissionScope() {
        let transient = TransientWindowIdentity.bundleID(for: 42)
        #expect(AccessibilityWindowService.isTransientFullscreenWindow(
            bundleID: transient, isShielding: true, isAXCorroborated: false
        ))
        #expect(AccessibilityWindowService.isTransientFullscreenWindow(
            bundleID: transient, isShielding: false, isAXCorroborated: true
        ))
        #expect(!AccessibilityWindowService.isTransientFullscreenWindow(
            bundleID: "com.example.game", isShielding: true, isAXCorroborated: false
        ))
        #expect(!AccessibilityWindowService.isTransientFullscreenWindow(
            bundleID: transient, isShielding: false, isAXCorroborated: false
        ))
    }

    // AX role/subrole is a snapshot, not a verdict: an app that hasn't answered AX yet, or a
    // window on a Space that isn't showing (kAXWindows cannot see it there at all), is neither
    // trackable nor untrackable. Only a positively-untrackable window may be dropped outright;
    // an AX-unknown window instead falls back to this CG-only heuristic.
    @Test("An AX-unknown window is plausible only when every CG signal agrees")
    func classifiesPlausibleUntrackedWindows() {
        #expect(AccessibilityWindowService.isPlausibleUntrackedWindow(
            layer: 0, isRegularApp: true, hasResolvedDesktop: true
        ))
        #expect(!AccessibilityWindowService.isPlausibleUntrackedWindow(
            layer: 3, isRegularApp: true, hasResolvedDesktop: true
        ))
        #expect(!AccessibilityWindowService.isPlausibleUntrackedWindow(
            layer: nil, isRegularApp: true, hasResolvedDesktop: true
        ))
        #expect(!AccessibilityWindowService.isPlausibleUntrackedWindow(
            layer: 0, isRegularApp: false, hasResolvedDesktop: true
        ))
        #expect(!AccessibilityWindowService.isPlausibleUntrackedWindow(
            layer: 0, isRegularApp: true, hasResolvedDesktop: false
        ))
    }

    // As a regular app Debut enumerates its own windows like any other, and the overlay joins
    // all Spaces, so admitting it would render the overlay inside itself. Debut's own windows
    // therefore enter by consent only: the Settings window registers itself, nothing else does.
    @Test("Debut's own windows are refused unless explicitly admitted")
    func ownWindowsRequireConsent() {
        let ownPID: pid_t = 501
        #expect(AccessibilityWindowService.admitsWindow(
            windowID: 10, ownerPID: 900, currentPID: ownPID, consentedOwnWindowIDs: []
        ))
        #expect(!AccessibilityWindowService.admitsWindow(
            windowID: 10, ownerPID: ownPID, currentPID: ownPID, consentedOwnWindowIDs: []
        ))
        #expect(AccessibilityWindowService.admitsWindow(
            windowID: 10, ownerPID: ownPID, currentPID: ownPID, consentedOwnWindowIDs: [10]
        ))
        #expect(!AccessibilityWindowService.admitsWindow(
            windowID: 11, ownerPID: ownPID, currentPID: ownPID, consentedOwnWindowIDs: [10]
        ))
    }

    // Plausibility gates admission, so it may rest on ambiguous evidence: a window macOS
    // cannot place on one desktop is refused entry but proves nothing, because an all-Spaces
    // or fullscreen window looks the same. Eviction cannot use that same bar — it needs a
    // positive statement that the thing is not a window, or it would park real windows.
    //
    // The cases below are measured, not invented. Dia window 4797 on 2026-08-31 was an 84x77
    // surface on layer 3 that CGWindowList kept reporting for hours after it stopped being a
    // window, while Dia 4794 was a real 2338x1440 browser window on layer 0.
    @Test("Only a positive Core Graphics verdict disqualifies an assigned window")
    func disqualifiesWindowsThatCannotBeWindows() {
        #expect(AccessibilityWindowService.isDisqualifiedWindow(
            layer: 3, bounds: CGRect(x: 0, y: 0, width: 84, height: 77)
        ))
        #expect(AccessibilityWindowService.isDisqualifiedWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 10, height: 10)
        ))
        #expect(!AccessibilityWindowService.isDisqualifiedWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440)
        ))
        // An absent layer is missing evidence, not a verdict.
        #expect(!AccessibilityWindowService.isDisqualifiedWindow(
            layer: nil, bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440)
        ))
    }

    // KHA-786: four real Notion windows were parked for 23 hours after their frames collapsed
    // (2x2 captures) while Notion was inactive, then came back unchanged when it activated.
    // Only the layer is a statement about what a surface is; a small frame can be a real
    // window's presentation, so it refuses a new window but never evicts an assigned one.
    @Test("Only a non-application layer evicts an assigned window; a small frame refuses")
    func disqualificationReasons() {
        #expect(AccessibilityWindowService.disqualification(
            layer: 3, bounds: CGRect(x: 0, y: 0, width: 84, height: 77)
        ) == .nonApplicationLayer)
        #expect(AccessibilityWindowService.disqualification(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 2, height: 1440)
        ) == .smallWidth)
        #expect(AccessibilityWindowService.disqualification(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 1442, height: 2)
        ) == .smallHeight)
        #expect(AccessibilityWindowService.disqualification(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 1442, height: 1440)
        ) == nil)
        #expect(WindowDisqualification.nonApplicationLayer.evictsAssignedWindow)
        #expect(!WindowDisqualification.smallWidth.evictsAssignedWindow)
        #expect(!WindowDisqualification.smallHeight.evictsAssignedWindow)
    }

    // Admission used to consult size and parentage only for a window Accessibility could not
    // classify, while eviction parked any assigned window on those same two verdicts. A window
    // AX called trackable was therefore parked and re-admitted from the same snapshot on every
    // pass: CrossOver window 44254 was parked `disqualified` at 2026-09-02T14:16:55Z and parked
    // again at 14:23:06Z, which it could only be after being let back in.
    //
    // Parentage is the sharper of the two. A dismissed sheet or popup keeps a layer-0 backing
    // surface with a resolved desktop, so every other CG signal agrees it is a window; only the
    // window server disagrees, recording the surface as attached to the window it was raised
    // over. Measured 2026-09-04 across 287 windows, 7 carried a parent and every one was a sheet
    // or popup — System Settings' dismissed chain 62511/62513/62516 and Dia's 424x200 popup 62652.
    @Test("An eviction verdict refuses a window whatever Accessibility calls it")
    func evictionVerdictsRefuseRegardlessOfAXClassification() {
        #expect(AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 480, height: 531),
            hasParentWindow: true, isOrderedOutGhost: false
        ))
        #expect(AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: 3, bounds: CGRect(x: 0, y: 0, width: 84, height: 77),
            hasParentWindow: false, isOrderedOutGhost: false
        ))
        #expect(AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 10, height: 10),
            hasParentWindow: false, isOrderedOutGhost: false
        ))
        #expect(!AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
            hasParentWindow: false, isOrderedOutGhost: false
        ))
        // Admission may refuse on ambiguous evidence, but this predicate carries an eviction
        // verdict, so it must stay silent where eviction is: a missing layer is not a verdict.
        #expect(!AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: nil, bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
            hasParentWindow: false, isOrderedOutGhost: false
        ))
    }

    // Chrome's dismissed omnibox popup 12791 is layer 0, 992x89, unparented, and SkyLight resolves
    // it onto desktop 3, so every other admission signal accepts it. Only the window server's
    // ordered-in bit disagrees, and unlike Accessibility it answers from any desktop — which is
    // what lets a first launch refuse the window before the user has ever visited desktop 3.
    @Test("An ordered-out ghost is refused on a desktop Accessibility cannot see")
    func orderedOutGhostIsAnEvictionVerdict() {
        #expect(AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 992, height: 89),
            hasParentWindow: false, isOrderedOutGhost: true
        ))
        // A full-size window is refused on this verdict alone, so the ghost reading cannot be
        // mistaken for a restatement of the size floor.
        #expect(AccessibilityWindowService.evictionVerdictRefusesWindow(
            layer: 0, bounds: CGRect(x: 0, y: 0, width: 2338, height: 1440),
            hasParentWindow: false, isOrderedOutGhost: true
        ))
    }

    // Minimizing or hiding also clears the ordered-in bit, so the raw bit would delete windows the
    // user still expects to switch to. Measured 2026-09-22 on TextEdit, Preview and nwjs: minimize
    // sets tag 1<<60, which `orderedOutWindowIDs` filters out at the source, and hiding an app is
    // reported by AppKit. Tag 1<<39 is not usable for the hidden case — hidden Music's window 17973
    // is a real AXWindow yet carries no bit 39, while hidden Calendar's window does.
    @Test("A hidden app's windows are not ordered-out ghosts")
    func hiddenAppWindowsSurviveTheOrderedOutVerdict() {
        let ghosts = AccessibilityWindowService.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: [12791, 17973],
            ownerPIDs: [12791: 90962, 17973: 48584],
            hiddenPIDs: [48584]
        )
        #expect(ghosts == [12791])
    }

    @Test("A window tagged as hidden by its app is not a ghost before AppKit reports the app hidden")
    func hideTaggedWindowSurvivesBeforeAppKitReportsTheHide() {
        let ghosts = AccessibilityWindowService.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: [12791, 17973],
            ownerPIDs: [12791: 90962, 17973: 48584],
            hiddenPIDs: [],
            hiddenTaggedWindowIDs: [17973]
        )
        #expect(ghosts == [12791])
    }

    @Test("A hidden Chrome window and its orphan popup have different window identities")
    func hiddenChromePopupIsNotAWindow() {
        let ghosts = AccessibilityWindowService.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: [12789, 12791],
            ownerPIDs: [12789: 90962, 12791: 90962],
            hiddenPIDs: [90962],
            hiddenTaggedWindowIDs: [12789],
            axWindowIDsByPID: [90962: [12789]],
            windowDesktops: [12789: 3, 12791: 3]
        )
        #expect(ghosts == [12791])
    }

    @Test("An inconclusive AX lookup preserves a hidden window")
    func hiddenWindowWithNoCorroboratedPeerSurvives() {
        let ghosts = AccessibilityWindowService.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: [17973],
            ownerPIDs: [17973: 48584],
            hiddenPIDs: [48584],
            hiddenTaggedWindowIDs: [],
            axWindowIDsByPID: [:],
            windowDesktops: [17973: 2]
        )
        #expect(ghosts.isEmpty)
    }

    @Test("AX identity protects a real hidden window without an app-hide tag")
    func axNamedHiddenWindowSurvivesWithoutHideTag() {
        let ghosts = AccessibilityWindowService.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: [17973, 17974],
            ownerPIDs: [17973: 48584, 17974: 48584],
            hiddenPIDs: [48584],
            hiddenTaggedWindowIDs: [],
            axWindowIDsByPID: [48584: [17973, 17974]],
            windowDesktops: [17973: 2, 17974: 2]
        )
        #expect(ghosts.isEmpty)
    }

    // A window whose owner is not among the running apps has no hidden state to consult. Treating
    // that as "not hidden" would let an unresolved owner delete a real window, so the verdict has
    // to abstain instead.
    @Test("An ordered-out window with an unresolved owner is not a ghost")
    func unresolvedOwnerIsNotAGhostVerdict() {
        let ghosts = AccessibilityWindowService.orderedOutGhostWindowIDs(
            orderedOutWindowIDs: [12791],
            ownerPIDs: [:],
            hiddenPIDs: []
        )
        #expect(ghosts.isEmpty)
    }

    // The two predicates deliberately disagree here, and that gap is the whole design: a
    // fullscreen or all-Spaces window resolves to no single desktop, so it is not plausible
    // enough to admit, yet nothing about it says it is not a window.
    @Test("A window with no resolved desktop is unadmitted but not disqualified")
    func unresolvedDesktopIsNotADisqualification() {
        let bounds = CGRect(x: 0, y: 0, width: 2338, height: 1440)
        #expect(!AccessibilityWindowService.isPlausibleUntrackedWindow(
            layer: 0, isRegularApp: true, hasResolvedDesktop: false
        ))
        #expect(!AccessibilityWindowService.isDisqualifiedWindow(layer: 0, bounds: bounds))
    }

    // Values measured 2026-09-01 across all four desktops, sampling each window while its own
    // desktop was the showing one: of 23 CG-plausible windows, 22 were listed by AX and the
    // only exception was Chrome's dismissed omnibox popup.
    @Test("AX silence about a window on the showing desktop contradicts it")
    func accessibilitySilenceOnShowingDesktopIsAVerdict() {
        // Chrome 17776, 1541x89, desktop 3 while desktop 3 showed; Chrome answered with 2 windows.
        #expect(AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: 3, showingDesktop: 3, appAXAnswerCoversShowingDesktop: true
        ))
        // Phoenix Slides explicitly names 31426 but gives its subrole as AXUnknown. The
        // classification is inconclusive, but it is not AX silence and cannot contradict the
        // same window AX just returned.
        #expect(!AccessibilityWindowService.accessibilityContradictsWindow(
            isNamedByAX: true,
            windowDesktop: 3,
            showingDesktop: 3,
            appAXAnswerCoversShowingDesktop: true
        ))
    }

    // Dia can return an incomplete kAXWindows list while kAXFocusedWindow still identifies
    // the real browser window. Focus is a positive AX statement and must protect that window
    // from being mistaken for an abandoned same-process surface.
    @Test("The AX-focused window is confirmed when the AX window list omits it")
    func focusedWindowAugmentsAXNames() {
        let listed: [pid_t: Set<CGWindowID>] = [40694: [47452]]

        #expect(AccessibilityWindowService.confirmedAXWindowIDs(
            listedByPID: listed,
            focusedWindowID: 4794
        ) == [47452, 4794])
        #expect(AccessibilityWindowService.confirmedAXWindowIDs(
            listedByPID: listed,
            focusedWindowID: nil
        ) == [47452])
    }

    @Test("AX silence is not a verdict when AX could not have seen the window")
    func accessibilitySilenceElsewhereIsNotAVerdict() {
        // Dia 4794 really is on desktop 0; Dia reports exactly one AX window, the showing one.
        #expect(!AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: 0, showingDesktop: 3, appAXAnswerCoversShowingDesktop: true
        ))
        // An app AX answers nothing for cannot contradict anything, or every one of its
        // windows would be refused at once.
        #expect(!AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: 3, showingDesktop: 3, appAXAnswerCoversShowingDesktop: false
        ))
        // All-Spaces and fullscreen windows resolve to no desktop, so there is no moment at
        // which AX is known to have been able to see them.
        #expect(!AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: nil, showingDesktop: 3, appAXAnswerCoversShowingDesktop: true
        ))
        #expect(!AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: 3, showingDesktop: nil, appAXAnswerCoversShowingDesktop: true
        ))
    }

    // Debut samples on activeSpaceDidChangeNotification, when the window server has switched
    // but `kAXWindows` has not. KHA-582 shipped without this and parked two genuine windows —
    // Notion 182 and Ghostty 78 — on the transition into their own desktop, while an audit a
    // second later showed AX naming both. Whether AX answered is not the question; whether its
    // answer describes the desktop now showing is.
    @Test("An AX answer that names only another desktop cannot contradict anything")
    func laggingAXAnswerCorroboratesNothing() {
        // Ghostty pid 653 settled on desktop 0: AX names 78, which SkyLight puts on desktop 0.
        #expect(AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [653: [78]],
            windowDesktops: [78: 0, 45: 3, 79: 1],
            showingDesktop: 0
        ) == [653])

        // The same app one moment earlier, its AX answer still describing desktop 3.
        #expect(AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [653: [45]],
            windowDesktops: [78: 0, 45: 3, 79: 1],
            showingDesktop: 0
        ).isEmpty)
    }

    @Test("A corroborated AX answer still contradicts the ghost it declines to name")
    func corroboratedAXAnswerStillContradicts() {
        // Chrome pid 89895 on desktop 3 named 17774 and 18191, both on desktop 3, and declined
        // to name the dismissed omnibox popup 17776, which is on desktop 3 too.
        #expect(AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [89895: [17774, 18191]],
            windowDesktops: [17774: 3, 18191: 3, 17776: 3],
            showingDesktop: 3
        ) == [89895])
    }

    @Test("A directly focused window corroborates its desktop when the AX list omits it")
    func focusedWindowCorroboratesShowingDesktop() {
        // Dia can omit its real focused browser window from `kAXWindows` while returning that
        // same window from `kAXFocusedWindow`. The direct answer proves AX can see desktop 0,
        // so its silence about the changing empty-title surface on desktop 0 is a contradiction.
        let corroborated = AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [40694: []],
            focusedWindowID: 4794,
            focusedWindowPID: 40694,
            windowDesktops: [4794: 0, 51100: 0],
            showingDesktop: 0
        )

        #expect(corroborated == [40694])
        #expect(AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: 0,
            showingDesktop: 0,
            appAXAnswerCoversShowingDesktop: corroborated.contains(40694)
        ))
    }

    // KHA-1000. AX reads are bounded, so under load an app's window list can time out while its
    // focused-window read still answers. That partial answer names one window; counting it as
    // coverage would contradict, and evict, every other window the app has on that desktop.
    @Test("An app whose AX read timed out corroborates nothing, even through its focused window")
    func timedOutAppCorroboratesNothing() {
        let corroborated = AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [:],
            focusedWindowID: 4794,
            focusedWindowPID: 40694,
            unansweredPIDs: [40694],
            windowDesktops: [4794: 0, 51100: 0],
            showingDesktop: 0
        )

        #expect(corroborated.isEmpty)
        #expect(!AccessibilityWindowService.accessibilityContradictsWindow(
            windowDesktop: 0,
            showingDesktop: 0,
            appAXAnswerCoversShowingDesktop: corroborated.contains(40694)
        ))
    }

    @Test("With no showing desktop no AX answer corroborates")
    func noShowingDesktopCorroboratesNothing() {
        #expect(AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [653: [78]],
            windowDesktops: [78: 0],
            showingDesktop: nil
        ).isEmpty)
        // A window AX named that SkyLight places nowhere says nothing about the showing desktop.
        #expect(AccessibilityWindowService.appPIDsWhoseAXAnswerCoversShowingDesktop(
            axWindowIDsByPID: [653: [78]],
            windowDesktops: [:],
            showingDesktop: 0
        ).isEmpty)
    }

    @Test("A contradiction outlives the desktop that produced it")
    func contradictionIsRememberedAcrossDesktops() {
        var registry = AXContradictionRegistry()
        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        // AX can only contradict from the window's own desktop, so a verdict that expired
        // when the user switched away would be re-admitted on the very next snapshot.
        #expect(registry.refuses(windowID: 17776, owner: 89895))
    }

    @Test("A remembered contradiction clears the moment AX names the window")
    func contradictionSelfHealsWhenAXCatchesUp() {
        var registry = AXContradictionRegistry()
        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        registry.clear(windowIDs: [17776])
        #expect(!registry.refuses(windowID: 17776, owner: 89895))
    }

    @Test("A recycled window ID does not inherit the previous owner's contradiction")
    func contradictionIsKeyedToItsOwner() {
        var registry = AXContradictionRegistry()
        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        #expect(!registry.refuses(windowID: 17776, owner: 90001))
        // Chrome exiting takes its verdicts with it.
        registry.retainOnly(owners: [90001])
        #expect(!registry.refuses(windowID: 17776, owner: 89895))
    }

    // The verdict has to be at least as durable as the assignment it overrules. Chrome's
    // omnibox ghost 17776 was parked at 18:25:07 and restored by the next launch's startup
    // reconcile at 18:37:05, because AX can only contradict a window while its own desktop is
    // showing and that is rarely the desktop Debut launches onto.
    @Test("A contradiction survives a Debut restart while its owner keeps running")
    func contradictionSurvivesARestart() {
        var registry = AXContradictionRegistry()
        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        let restored = AXContradictionRegistry(
            records: registry.records,
            runningBundleIDsByPID: [89895: "com.google.Chrome"]
        )
        #expect(restored.refuses(windowID: 17776, owner: 89895))
    }

    // `listWindows()` clears and prunes the registry on every call, so persisting on each
    // mutation would write the file from the overlay-open path. Only a real change may be
    // reported, and the registry is the only thing that can tell one from a no-op.
    @Test("The registry reports only mutations that changed it")
    func registryRevisionTracksRealChanges() {
        var registry = AXContradictionRegistry()
        let empty = registry.revision

        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        let recorded = registry.revision
        #expect(recorded != empty)

        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        #expect(registry.revision == recorded)

        registry.clear(windowIDs: [99999])
        registry.retainOnly(owners: [89895])
        #expect(registry.revision == recorded)

        registry.clear(windowIDs: [17776])
        #expect(registry.revision != recorded)
    }

    @Test("A restored contradiction is discarded unless the same process still owns it")
    func restoredContradictionRequiresTheSameProcess() {
        var registry = AXContradictionRegistry()
        registry.record(windowID: 17776, owner: 89895, bundleID: "com.google.Chrome")
        // macOS reissues PIDs from low numbers on every relaunch, so the number alone does not
        // identify the owner and a stale verdict would refuse a stranger's real window.
        #expect(!AXContradictionRegistry(
            records: registry.records,
            runningBundleIDsByPID: [89895: "com.apple.Preview"]
        ).refuses(windowID: 17776, owner: 89895))
        #expect(!AXContradictionRegistry(
            records: registry.records,
            runningBundleIDsByPID: [:]
        ).refuses(windowID: 17776, owner: 89895))
    }

    // KHA-1047. Reconcile asks four questions of one moment, and each used to sweep every app's
    // AX windows again: 19s at a launch shortly after boot, with apps still answering slowly.
    @Test("A shared sweep asks every app for its AX windows once")
    func sharedSweepAsksAccessibilityOnce() {
        let service = AccessibilityWindowService(windowCaptureEnabled: false)
        let sweeps = CaptureCounter()
        service.onFullAccessibilitySweep = { sweeps.increment() }

        _ = service.listWindows()
        _ = service.listUntrackableWindowIDs()
        #expect(sweeps.value == 2)

        service.withSharedAccessibilitySweep {
            _ = service.listWindows()
            _ = service.listUntrackableWindowIDs()
            _ = service.listWindows()
        }
        #expect(sweeps.value == 3)

        // The pass ends with its closure; a later read sees the apps as they are then.
        _ = service.listUntrackableWindowIDs()
        #expect(sweeps.value == 4)
    }

    // KHA-1045. A lookup for one app's windows runs the full admission pipeline but asks only
    // that app over Accessibility, so it answers what the full listing answers for that app.
    @Test("An owner-scoped listing asks no other app and admits what the full listing does")
    func ownerScopedListingMatchesFullListing() {
        let service = AccessibilityWindowService(windowCaptureEnabled: false)
        let sweeps = CaptureCounter()
        service.onFullAccessibilitySweep = { sweeps.increment() }

        let full = service.listWindows()
        #expect(sweeps.value == 1)
        for ownerPID in Set(full.map(\.ownerPID)) {
            let scoped = service.listWindows(ownerPIDs: [ownerPID])
            #expect(scoped.map(\.windowID) == full.filter { $0.ownerPID == ownerPID }.map(\.windowID))
        }
        #expect(service.listWindows(ownerPIDs: [ProcessInfo.processInfo.processIdentifier]).isEmpty)
        #expect(sweeps.value == 1)
    }

    @Test("Disabled live previews neither enumerate nor capture")
    func disabledLivePreviewsAvoidCapture() async {
        let service = AccessibilityWindowService(windowCaptureEnabled: false)
        let counter = CaptureCounter()
        let enumerations = CaptureCounter()

        await service.captureWindowImages(
            windowIDs: [kCGNullWindowID],
            budget: PreviewCaptureBudget(stageScale: 1.5, displaySizes: []),
            onEnumerated: { _ in enumerations.increment() }
        ) { _ in
            counter.increment()
        }
        #expect(counter.value == 0)
        #expect(enumerations.value == 0)
    }

    @Test("Preview validation checks pixels rather than image presence")
    func previewValidationChecksPixelVariation() throws {
        let uniform = try #require(makeImage(bytes: [127, 127]))
        let varied = try #require(makeImage(bytes: [0, 255]))

        #expect(!WindowImageStatistics.holdsContent(uniform))
        #expect(WindowImageStatistics.holdsContent(varied))
    }

    /// A terminal sitting at a prompt puts content on well under 1% of its pixels. Validation
    /// runs on the downscaled capture, so it has to survive the downscale rather than rely on
    /// landing a sample on one of those pixels.
    @Test("Sparse window content survives preview validation", arguments: [
        (background: UInt8(255), ink: UInt8(0)),
        (background: UInt8(0), ink: UInt8(255)),
    ])
    func sparseContentSurvivesPreviewValidation(background: UInt8, ink: UInt8) throws {
        let sparse = try #require(makeSparseContentImage(
            width: 356,
            height: 640,
            background: background,
            ink: ink,
            inkRows: 2
        ))

        #expect(WindowImageStatistics.holdsContent(sparse))
    }

    @Test("A capture with no content at all is still rejected", arguments: [UInt8(0), 127, 255])
    func flatCaptureIsRejected(value: UInt8) throws {
        let flat = try #require(makeSparseContentImage(
            width: 356,
            height: 640,
            background: value,
            ink: value,
            inkRows: 0
        ))

        #expect(!WindowImageStatistics.holdsContent(flat))
    }

    /// The fixtures above are opaque and square; a window capture is neither, because the
    /// window's rounded corners are transparent in the source.
    ///
    /// This is the worst case rather than the common one: at the 16x16 analysis grid a real
    /// capture averages the corner away almost entirely (21 live windows all reported minimum
    /// alpha 249-255). The fixture is kept sharp deliberately, so the predicate is held to the
    /// hardest version of the case rather than the one that happens to be easy.
    @Test(
        "A blank capture is rejected despite its rounded corners",
        arguments: [UInt8(0), 127, 255]
    )
    func flatRoundedCaptureIsRejected(value: UInt8) throws {
        let flat = try #require(makeWindowCaptureImage(
            width: 356,
            height: 640,
            cornerRadius: 12,
            background: value,
            ink: value,
            inkRows: 0
        ))

        #expect(!WindowImageStatistics.holdsContent(flat))
    }

    /// The other half of the same fixture: rejecting every rounded capture would be just as
    /// wrong, so real content behind the same corners must still be accepted.
    @Test(
        "Rounded corners do not cause real content to be rejected",
        arguments: [
            (background: UInt8(255), ink: UInt8(0)),
            (background: UInt8(0), ink: UInt8(255)),
        ]
    )
    func roundedCaptureWithContentIsAccepted(background: UInt8, ink: UInt8) throws {
        let sparse = try #require(makeWindowCaptureImage(
            width: 356,
            height: 640,
            cornerRadius: 12,
            background: background,
            ink: ink,
            inkRows: 2
        ))

        #expect(WindowImageStatistics.holdsContent(sparse))
    }

    /// The case this predicate exists for, taken from a real dumped capture. Notion's windows
    /// come back as a blank page carrying nothing but the traffic lights in one corner, and
    /// those three dots are enough to put the luminance *range* at 15 and 24 — above a real
    /// terminal at a prompt, which measured 35 with content spread over the whole frame. Range
    /// therefore cannot separate the two classes at all, whatever it is thresholded at.
    ///
    /// What separates them is where the variance sits: a blank window varies in one corner, and
    /// a window with content varies across many cells of the grid.
    @Test("A blank capture carrying only traffic lights is rejected", arguments: [UInt8(255), 0])
    func trafficLightOnlyCaptureIsRejected(background: UInt8) throws {
        let blank = try #require(makeTrafficLightCaptureImage(
            width: 356,
            height: 640,
            cornerRadius: 12,
            background: background,
            inkRows: 0
        ))

        #expect(!WindowImageStatistics.holdsContent(blank))
    }

    /// The same window once it has painted something: the traffic lights are still there, so
    /// this differs from the fixture above only in the content the predicate is meant to see.
    @Test("Content alongside traffic lights is accepted", arguments: [UInt8(255), 0])
    func trafficLightCaptureWithContentIsAccepted(background: UInt8) throws {
        let content = try #require(makeTrafficLightCaptureImage(
            width: 356,
            height: 640,
            cornerRadius: 12,
            background: background,
            inkRows: 2
        ))

        #expect(WindowImageStatistics.holdsContent(content))
    }

    @Test("List running apps")
    func listApps() {
        let svc = MockWindowService()
        svc.apps = [
            AppInfo(bundleID: "com.a", name: "A", pid: 100, isHidden: false),
            AppInfo(bundleID: "com.b", name: "B", pid: 200, isHidden: false),
        ]
        #expect(svc.listRunningApps().count == 2)
    }

    @Test("List windows")
    func listWindows() {
        let svc = MockWindowService()
        svc.windowList = [
            WindowInfo(windowID: 101, ownerBundleID: "com.a", ownerName: "A", ownerPID: 100, title: "T1", bounds: .zero, isOnScreen: true),
            WindowInfo(windowID: 202, ownerBundleID: "com.b", ownerName: "B", ownerPID: 200, title: "T2", bounds: .zero, isOnScreen: true),
        ]
        #expect(svc.listWindows().count == 2)
    }

    @Test("Visible app window follows Core Graphics front-to-back order past strips too thin to manage")
    func visibleFrontWindowOrder() {
        let document: [String: CGFloat] = ["X": 0, "Y": 0, "Width": 800, "Height": 600]
        let windows: [[CFString: Any]] = [
            [kCGWindowNumber: CGWindowID(999), kCGWindowOwnerPID: pid_t(22),
             kCGWindowLayer: 25, kCGWindowBounds: document],
            [kCGWindowNumber: CGWindowID(101), kCGWindowOwnerPID: pid_t(11),
             kCGWindowLayer: 0, kCGWindowBounds: document],
            [kCGWindowNumber: CGWindowID(150), kCGWindowOwnerPID: pid_t(22),
             kCGWindowLayer: 0,
             kCGWindowBounds: ["X": 0, "Y": 0, "Width": 2_560, "Height": 32] as [String: CGFloat]],
            [kCGWindowNumber: CGWindowID(202), kCGWindowOwnerPID: pid_t(22),
             kCGWindowLayer: 0, kCGWindowBounds: document],
            [kCGWindowNumber: CGWindowID(303), kCGWindowOwnerPID: pid_t(22),
             kCGWindowLayer: 0, kCGWindowBounds: document],
        ]

        #expect(AccessibilityWindowService.frontmostManageableWindowID(
            ownerPID: 22,
            in: windows
        ) == 202)
        let trace = AccessibilityWindowService.visibleWindowZOrder(ownerPID: 22, in: windows)
        #expect(trace.map(\.windowID) == [999, 150, 202, 303])
        #expect(trace.map(\.orderIndex) == [0, 2, 3, 4])
        #expect(trace.map(\.layer) == [25, 0, 0, 0])
    }

    @Test("Raise window")
    func raiseWindow() {
        let svc = MockWindowService()
        #expect(svc.raiseWindow(windowID: 101))
        #expect(svc.raisedWindowID == 101)
        #expect(svc.raisedWindowIDs == [101])
    }

    @Test("Raise tracks all raised windows")
    func raiseMultiple() {
        let svc = MockWindowService()
        _ = svc.raiseWindow(windowID: 101)
        _ = svc.raiseWindow(windowID: 202)
        #expect(svc.raisedWindowIDs == [101, 202])
        #expect(svc.raisedWindowID == 202)
    }

    @Test("Close window records the targeted window")
    func closeWindow() {
        let svc = MockWindowService()
        svc.closeWindow(windowID: 202) { #expect($0) }
        #expect(svc.closedWindowIDs == [202])
    }

    @Test("Activate app")
    func activateApp() {
        let svc = MockWindowService()
        #expect(svc.activateApp(bundleID: "com.a"))
        #expect(svc.activatedBundleID == "com.a")
    }

    @Test("Activate an exact running application process")
    func activateAppProcess() {
        let svc = MockWindowService()
        #expect(svc.activateApp(pid: 79240))
        #expect(svc.activatedPID == 79240)
        #expect(svc.activatedBundleID == nil)
    }

    @Test("A resolved window element skips the running-app scan")
    func resolvedElementSkipsScan() {
        let service = AccessibilityWindowService()
        let element = AXUIElementCreateSystemWide()
        var scanCount = 0
        service.windowElementResolver = { _ in element }
        service.elementScanOverride = { _ in
            scanCount += 1
            return nil
        }

        _ = service.raiseWindow(windowID: 42)

        #expect(scanCount == 0)
    }

    @Test("An unresolved window element falls back to the running-app scan")
    func unresolvedElementFallsBackToScan() {
        let service = AccessibilityWindowService()
        let element = AXUIElementCreateSystemWide()
        var scannedWindowIDs: [CGWindowID] = []
        service.windowElementResolver = { _ in nil }
        service.elementScanOverride = { windowID in
            scannedWindowIDs.append(windowID)
            return element
        }

        _ = service.raiseWindow(windowID: 42)

        #expect(scannedWindowIDs == [42])
    }

    /// AppKit answers Accessibility requests for Debut's own windows on the main queue. Sent from
    /// the raise queue while main made an Accessibility call of its own, the two waited on each
    /// other and the tutorial froze the app (KHA-856).
    @MainActor
    @Test("Debut's own window is raised before returning, never from the raise queue")
    func ownWindowRaisesOnCaller() {
        let window = OffDesktopWindow()
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let service = AccessibilityWindowService()
        service.elementScanOverride = { _ in nil }
        let answered = OSAllocatedUnfairLock(initialState: false)

        service.raiseWindowDeferred(windowID: CGWindowID(window.windowNumber)) { _ in
            answered.withLock { $0 = true }
        }

        #expect(answered.withLock { $0 })
    }

    @MainActor
    @Test("Debut's own window is raised ahead of a desktop's reveal, and closed, before returning")
    func ownWindowRequestsRunOnCaller() {
        let window = OffDesktopWindow()
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let windowID = CGWindowID(window.windowNumber)
        let service = AccessibilityWindowService()
        let element = AXUIElementCreateSystemWide()
        service.windowElementResolver = { _ in element }
        let ranOnMain = OSAllocatedUnfairLock<[Bool]>(initialState: [])
        service.raiseElement = { _ in
            ranOnMain.withLock { $0.append(Thread.isMainThread) }
            return true
        }
        service.pressCloseButton = service.raiseElement
        let closed = OSAllocatedUnfairLock(initialState: false)

        let raised = service.raiseTrackedWindow(windowID: windowID, waitingAtMost: .seconds(0))
        service.closeWindow(windowID: windowID) { requested in closed.withLock { $0 = requested } }

        #expect(raised == true)
        #expect(closed.withLock { $0 })
        #expect(ranOnMain.withLock { $0 } == [true, true])
    }

    @Test("Another app's window is raised off the caller")
    func foreignWindowRaisesOffCaller() {
        let service = AccessibilityWindowService()
        let element = AXUIElementCreateSystemWide()
        service.windowElementResolver = { _ in element }
        let answered = OSAllocatedUnfairLock(initialState: false)
        let callerReturned = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)

        service.raiseWindowDeferred(windowID: 42) { _ in
            _ = callerReturned.wait(timeout: .now() + 5)
            answered.withLock { $0 = true }
            finished.signal()
        }
        let answeredBeforeReturning = answered.withLock { $0 }
        callerReturned.signal()

        #expect(!answeredBeforeReturning)
        #expect(finished.wait(timeout: .now() + 5) == .success)
    }

    @Test("A raised window is clicked to make it key even when its app names it as focused")
    func windowNamedFocusedIsStillClicked() {
        let service = AccessibilityWindowService()
        let element = AXUIElementCreateSystemWide()
        service.windowElementResolver = { _ in element }
        let posted = OSAllocatedUnfairLock(initialState: false)
        service.makeKeyWindow = { _ in
            posted.withLock { $0 = true }
            return .posted(status: 0)
        }
        let result = OSAllocatedUnfairLock<KeyWindowDelivery?>(initialState: nil)
        let finished = DispatchSemaphore(value: 0)
        let request = KeyWindowRequest(
            windowID: 42, ownerPID: 9_999, frontRequest: FrontRequestSequence().next()
        )
        service.raiseWindowDeferred(windowID: 42, thenMakingKey: request) { _, delivery in
            result.withLock { $0 = delivery }
            finished.signal()
        }

        #expect(finished.wait(timeout: .now() + 5) == .success)
        #expect(result.withLock { $0 } == .posted(status: 0))
        #expect(posted.withLock { $0 })
    }

    @Test("Raising without a resolver still scans, so untracked windows keep working")
    func missingResolverStillScans() {
        let service = AccessibilityWindowService()
        var scanCount = 0
        service.elementScanOverride = { _ in
            scanCount += 1
            return nil
        }

        _ = service.raiseWindow(windowID: 42)

        #expect(scanCount == 1)
    }

    /// The bound was the card's longest edge, so a portrait window in a landscape card was
    /// captured 1.8x taller than drawn and downsampled again on screen by the GPU's linear
    /// filter, which aliased its text at a 250% size setting (KHA-1098).
    @Test("A preview is kept at the pixels its card draws it at, not the card's longest edge")
    func previewKeepsDrawnPixels() {
        let display = CGSize(width: 2560, height: 1440)
        let budget = PreviewCaptureBudget(stageScale: 2.5, displaySizes: [display])
        let window = CGSize(width: 932, height: 1440)
        let drawn = StageMetrics.shaped(forDisplay: display).withPreviewScale(2.5)
            .adapted(toContentAspect: window.width / window.height)
            .previewImageRect(forImageAspect: window.width / window.height)

        let sizes = PreviewCaptureSize.pixelSizes(
            contentSize: window,
            pointPixelScale: 2,
            budget: budget
        )

        #expect(abs(CGFloat(sizes.drawn.height) - drawn.height * 2) <= 1)
        #expect(abs(CGFloat(sizes.drawn.width) - drawn.width * 2) <= 1)
        #expect(sizes.drawn.height < 500)
    }

    /// 2x kept 0.91 of a native capture's detail at a 250% size setting, 4x 1.01, for ~14ms
    /// more of Debut's CPU per capture against ~80ms the capture costs the system (KHA-1103).
    @Test("A preview is captured at four times its drawn pixels, for a sharp downsample")
    func captureOversamplesDrawnSize() {
        let budget = PreviewCaptureBudget(
            stageScale: 1.5,
            displaySizes: [CGSize(width: 2560, height: 1440)]
        )

        let sizes = PreviewCaptureSize.pixelSizes(
            contentSize: CGSize(width: 2226, height: 1440),
            pointPixelScale: 2,
            budget: budget
        )

        #expect(abs(sizes.captured.width - sizes.drawn.width * 4) <= 2)
        #expect(abs(sizes.captured.height - sizes.drawn.height * 4) <= 2)
    }

    @Test("Oversampling never asks for more than the window's own pixels")
    func oversampleStopsAtNativeSize() {
        let budget = PreviewCaptureBudget(
            stageScale: 4,
            displaySizes: [CGSize(width: 2560, height: 1440)]
        )

        let sizes = PreviewCaptureSize.pixelSizes(
            contentSize: CGSize(width: 1276, height: 738),
            pointPixelScale: 2,
            budget: budget
        )

        #expect(sizes.captured == .init(width: 2552, height: 1476))
    }

    @Test("A window smaller than its card is captured at native resolution")
    func smallCaptureKeepsNativeSize() {
        let budget = PreviewCaptureBudget(
            stageScale: 4,
            displaySizes: [CGSize(width: 1512, height: 982)]
        )

        let sizes = PreviewCaptureSize.pixelSizes(
            contentSize: CGSize(width: 300, height: 200),
            pointPixelScale: 1,
            budget: budget
        )

        #expect(sizes.drawn == .init(width: 300, height: 200))
        #expect(sizes.captured == .init(width: 300, height: 200))
    }

    @Test("A degenerate window still yields a capturable size")
    func degenerateCaptureSizeStaysValid() {
        let sizes = PreviewCaptureSize.pixelSizes(
            contentSize: .zero,
            pointPixelScale: 2,
            budget: PreviewCaptureBudget(stageScale: 1.5, displaySizes: [])
        )

        #expect(sizes.drawn == .init(width: 1, height: 1))
        #expect(sizes.captured == .init(width: 1, height: 1))
    }

    @Test("A larger size setting draws, and so captures, more pixels")
    func captureBudgetFollowsSizeSetting() {
        let display = CGSize(width: 1512, height: 982)
        let window = CGSize(width: 1512, height: 945)
        func drawn(_ scale: CGFloat) -> PreviewCaptureSize.Pixels {
            PreviewCaptureSize.pixelSizes(
                contentSize: window,
                pointPixelScale: 2,
                budget: PreviewCaptureBudget(stageScale: scale, displaySizes: [display])
            ).drawn
        }

        #expect(drawn(4).width > drawn(1.5).width)
        #expect(PreviewCaptureBudget(stageScale: 4, displaySizes: [display])
            != PreviewCaptureBudget(stageScale: 1.5, displaySizes: [display]))
    }

    @Test("A portrait display's taller card sets a portrait window's size")
    func captureBudgetCoversEveryDisplay() {
        let landscape = CGSize(width: 1512, height: 982)
        let portrait = CGSize(width: 1080, height: 1920)
        let window = CGSize(width: 1080, height: 1800)

        let both = PreviewCaptureBudget(stageScale: 2, displaySizes: [landscape, portrait])
            .drawnPointSize(forContentSize: window)
        let landscapeOnly = PreviewCaptureBudget(stageScale: 2, displaySizes: [landscape])
            .drawnPointSize(forContentSize: window)

        #expect(both.height > landscapeOnly.height)
    }

    @Test("A capture is downsampled to exactly the drawn pixels")
    func captureDownsamplesToDrawnSize() throws {
        let context = try #require(CGContext(
            data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                | CGBitmapInfo.byteOrder32Little.rawValue
        ))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let image = try #require(context.makeImage())

        let scaled = PreviewCaptureSize.downsampled(image, to: .init(width: 200, height: 150))

        #expect(scaled.width == 200)
        #expect(scaled.height == 150)
        #expect(PreviewCaptureSize.downsampled(scaled, to: .init(width: 200, height: 150)) === scaled)
    }
}

private func makeImage(bytes: [UInt8]) -> CGImage? {
    let colorSpace = CGColorSpaceCreateDeviceGray()
    guard let provider = CGDataProvider(data: Data(bytes) as CFData) else { return nil }
    return CGImage(
        width: bytes.count,
        height: 1,
        bitsPerComponent: 8,
        bitsPerPixel: 8,
        bytesPerRow: bytes.count,
        space: colorSpace,
        bitmapInfo: CGBitmapInfo(rawValue: 0),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

/// A flat background carrying `inkRows` rows of thin, evenly spaced marks, standing in for
/// text near the top of an otherwise empty window.
private func makeSparseContentImage(
    width: Int,
    height: Int,
    background: UInt8,
    ink: UInt8,
    inkRows: Int
) -> CGImage? {
    var pixels = [UInt8](repeating: background, count: width * height)
    for row in 0..<inkRows {
        let top = 8 + row * 20
        for y in top..<min(top + 11, height) {
            for x in stride(from: 10, to: min(300, width), by: 9) {
                for glyphColumn in x..<min(x + 4, width) {
                    pixels[y * width + glyphColumn] = ink
                }
            }
        }
    }
    guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
    return CGImage(
        width: width,
        height: height,
        bitsPerComponent: 8,
        bitsPerPixel: 8,
        bytesPerRow: width,
        space: CGColorSpaceCreateDeviceGray(),
        bitmapInfo: CGBitmapInfo(rawValue: 0),
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    )
}

/// What a ScreenCaptureKit window capture actually looks like: premultiplied BGRA whose corners
/// are transparent, because the window's own corner mask is part of the captured content.
/// `makeSparseContentImage` above is opaque grayscale, so it cannot exercise the corner case that
/// let blank captures through.
private func makeWindowCaptureImage(
    width: Int,
    height: Int,
    cornerRadius: CGFloat,
    background: UInt8,
    ink: UInt8,
    inkRows: Int
) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    context.addPath(CGPath(
        roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    ))
    context.clip()

    let level = { (value: UInt8) in CGFloat(value) / 255 }
    context.setFillColor(gray: level(background), alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    context.setFillColor(gray: level(ink), alpha: 1)
    for row in 0..<inkRows {
        let top = 8 + row * 20
        for x in stride(from: 10, to: min(300, width), by: 9) {
            context.fill(CGRect(x: x, y: top, width: 4, height: 11))
        }
    }
    return context.makeImage()
}

/// A window capture whose only guaranteed content is the traffic lights: three coloured dots in
/// the top-left corner, present whether or not the app has painted anything behind them.
private func makeTrafficLightCaptureImage(
    width: Int,
    height: Int,
    cornerRadius: CGFloat,
    background: UInt8,
    inkRows: Int
) -> CGImage? {
    guard let context = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    context.addPath(CGPath(
        roundedRect: CGRect(x: 0, y: 0, width: width, height: height),
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    ))
    context.clip()

    context.setFillColor(gray: CGFloat(background) / 255, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))

    let lights: [(CGFloat, CGFloat, CGFloat)] = [(1, 0.35, 0.33), (1, 0.74, 0.18), (0.16, 0.79, 0.25)]
    for (index, light) in lights.enumerated() {
        context.setFillColor(red: light.0, green: light.1, blue: light.2, alpha: 1)
        context.fillEllipse(in: CGRect(x: 14 + index * 20, y: height - 24, width: 12, height: 12))
    }

    context.setFillColor(gray: background > 127 ? 0 : 1, alpha: 1)
    for row in 0..<inkRows {
        let top = height - 80 - row * 20
        for x in stride(from: 10, to: min(300, width), by: 9) {
            context.fill(CGRect(x: x, y: top, width: 4, height: 11))
        }
    }
    return context.makeImage()
}

private final class CaptureCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var storedValue = 0

    var value: Int { lock.withLock { storedValue } }
    func increment() { lock.withLock { storedValue += 1 } }
}

@Suite("Recent value cache")
struct RecentValueCacheTests {
    private final class Loader: @unchecked Sendable {
        private let lock = NSLock()
        private var storedCalls = 0
        private var storedNanoseconds: UInt64 = 0
        var shouldFail = false
        var delaySeconds: Double = 0

        var calls: Int { lock.withLock { storedCalls } }
        var now: UInt64 { lock.withLock { storedNanoseconds } }
        func advance(milliseconds: UInt64) {
            lock.withLock { storedNanoseconds += milliseconds * 1_000_000 }
        }

        struct Failure: Error {}

        func load() async throws -> Int {
            let sequence = lock.withLock { () -> Int in
                storedCalls += 1
                return storedCalls
            }
            if delaySeconds > 0 { try? await Task.sleep(for: .seconds(delaySeconds)) }
            if shouldFail { throw Failure() }
            return sequence
        }
    }

    private func makeCache(_ loader: Loader, maximumAgeMilliseconds: UInt64 = 500) -> RecentValueCache<Int> {
        RecentValueCache(
            maximumAgeNanoseconds: maximumAgeMilliseconds * 1_000_000,
            now: { loader.now },
            load: { try await loader.load() }
        )
    }

    @Test("Callers that arrive during a load join it instead of starting another")
    func concurrentCallersShareOneLoad() async throws {
        // A presentation starts every window preview capture at the same instant,
        // and the enumeration costs tens of milliseconds no matter who asks for it.
        let loader = Loader()
        loader.delaySeconds = 0.05
        let cache = makeCache(loader)

        let values = try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<5 { group.addTask { try await cache.value() } }
            var collected: [Int] = []
            for try await value in group { collected.append(value) }
            return collected
        }

        #expect(loader.calls == 1)
        #expect(values == [1, 1, 1, 1, 1])
    }

    @Test("A value older than the maximum age is loaded again")
    func staleValueIsReloaded() async throws {
        let loader = Loader()
        let cache = makeCache(loader, maximumAgeMilliseconds: 500)

        #expect(try await cache.value() == 1)
        loader.advance(milliseconds: 100)
        #expect(try await cache.value() == 1)
        loader.advance(milliseconds: 500)
        #expect(try await cache.value() == 2)
        #expect(loader.calls == 2)
    }

    @Test("A failed load is not cached")
    func failedLoadIsNotCached() async throws {
        let loader = Loader()
        loader.shouldFail = true
        let cache = makeCache(loader)

        await #expect(throws: Loader.Failure.self) { try await cache.value() }
        loader.shouldFail = false
        #expect(try await cache.value() == 2)
    }
}
