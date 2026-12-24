import Carbon.HIToolbox

public final class EventTapKeyboardService: KeyboardService, ShortcutRecordingService, @unchecked Sendable {
    static let eventTapQualityOfService: QualityOfService = .userInteractive
    static let deliveryQualityOfService: DispatchQoS = .userInteractive
    private let lifecycleLock = NSLock()
    private var storedIsRunning: Bool = false
    private var storedEventTapRunsOnDedicatedThread: Bool = false
    public var isRunning: Bool {
        lifecycleLock.withLock { storedIsRunning }
    }
    public var eventTapRunsOnDedicatedThread: Bool {
        lifecycleLock.withLock { storedEventTapRunsOnDedicatedThread }
    }
    private weak var delegate: KeyboardEventDelegate?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var eventTapRunLoop: CFRunLoop?
    private var eventTapThread: Thread?
    private var spaceManagerActive: Bool = false
    private var sessionLocked: Bool = false
    private var sessionPrimaryModifier: CGEventFlags?
    private var sessionTriggerKeyCode: Int64?
    private var quickSwitchKeysDown: Set<Int64> = []
    /// Presses whose key-down reached the foreground app and whose release has not arrived yet.
    private var passedKeysDown: Set<Int64> = []
    /// What the tap held after its latest event, published for diagnostics on other threads.
    private let diagnosticsLock = NSLock()
    private var publishedConsumedPresses: [Int64: Int] = [:]
    private var publishedLastKeys: [Int64: LastKeyDecisions] = [:]
    private var publishedClaims = KeyboardTapClaims()
    private let configurationLock = NSLock()
    private var storedDesktopNavigationAvailable = true
    public var desktopNavigationAvailable: Bool {
        get { configurationLock.withLock { storedDesktopNavigationAvailable } }
        set { configurationLock.withLock { storedDesktopNavigationAvailable = newValue } }
    }
    private var storedFeatures = FeatureSettings()
    public var features: FeatureSettings {
        get { configurationLock.withLock { storedFeatures } }
        set { configurationLock.withLock { storedFeatures = newValue } }
    }
    private var storedOnModifierPressed: (@Sendable () -> Void)?
    /// Called on the tap's thread. Modifiers still arrive while Secure Input hides key presses.
    var onModifierPressed: (@Sendable () -> Void)? {
        get { configurationLock.withLock { storedOnModifierPressed } }
        set { configurationLock.withLock { storedOnModifierPressed = newValue } }
    }
    private var storedOverlayVisible: Bool = false
    private var storedReleasesDelivered: UInt64 = 0
    public var releasesDelivered: UInt64 {
        configurationLock.withLock { storedReleasesDelivered }
    }
    private var storedKeyBindings: KeyBindings = KeyBindings()
    private var storedQuickSwitchModifiers: ShortcutModifiers = .control
    private var storedQuickSwitchSameApplicationModifiers = ShortcutModifiers(
        control: true,
        option: true
    )
    private var storedApplicationShortcuts: [ApplicationShortcut] = []
    private var shortcutRecordingHandler: (@MainActor @Sendable (KeyCombo?) -> Void)?
    private var shortcutRecordingKeysDown: Set<Int64> = []
    private var storedHeldCycleMinimumInterval: TimeInterval =
        AppSettings.defaultHeldCycleMinimumInterval
    private var lastAcceptedCycleNanoseconds: UInt64?
    private let monotonicNanoseconds: @Sendable () -> UInt64
    private let overlayPresentationRecorder: OverlayPresentationRecorder
    private let performanceRecorder: PerformanceRecorder
    private let listensToSession: Bool
    private let desktopNavigationBlocked: @Sendable () -> Bool

    public var overlayVisible: Bool {
        get { configurationLock.withLock { storedOverlayVisible } }
        set { configurationLock.withLock { storedOverlayVisible = newValue } }
    }
    public var keyBindings: KeyBindings {
        get { configurationLock.withLock { storedKeyBindings } }
        set { configurationLock.withLock { storedKeyBindings = newValue } }
    }
    public var quickSwitchModifiers: ShortcutModifiers {
        get { configurationLock.withLock { storedQuickSwitchModifiers } }
        set { configurationLock.withLock { storedQuickSwitchModifiers = newValue } }
    }
    public var quickSwitchSameApplicationModifiers: ShortcutModifiers {
        get { configurationLock.withLock { storedQuickSwitchSameApplicationModifiers } }
        set { configurationLock.withLock { storedQuickSwitchSameApplicationModifiers = newValue } }
    }

    public var applicationShortcuts: [ApplicationShortcut] {
        get { configurationLock.withLock { storedApplicationShortcuts } }
        set { configurationLock.withLock { storedApplicationShortcuts = newValue } }
    }

    public var heldCycleMinimumInterval: TimeInterval {
        get { configurationLock.withLock { storedHeldCycleMinimumInterval } }
        set { configurationLock.withLock { storedHeldCycleMinimumInterval = newValue } }
    }

    public init(
        listensToSession: Bool = true,
        desktopNavigationBlocked: @escaping @Sendable () -> Bool = { false },
        overlayPresentationRecorder: OverlayPresentationRecorder = .shared,
        performanceRecorder: PerformanceRecorder = .shared,
        monotonicNanoseconds: @escaping @Sendable () -> UInt64 = {
            DispatchTime.now().uptimeNanoseconds
        }
    ) {
        self.listensToSession = listensToSession
        self.desktopNavigationBlocked = desktopNavigationBlocked
        self.overlayPresentationRecorder = overlayPresentationRecorder
        self.performanceRecorder = performanceRecorder
        self.monotonicNanoseconds = monotonicNanoseconds
    }

    /// A key-repeat rate set near zero would otherwise blur through every window on a single
    /// held Tab. Repeats arriving inside the pacing window are dropped rather than deferred, so
    /// the selection lands wherever the key was actually released.
    ///
    /// The clock is read outside the lock: it is a plain monotonic counter, and holding the
    /// configuration lock across it would put it on the event tap's critical path.
    private func shouldPaceHeldCycle(_ action: KeyAction, isAutoRepeat: Bool) -> Bool {
        guard action.isCycling else { return false }
        let now = monotonicNanoseconds()
        return configurationLock.withLock {
            let minimum = UInt64(max(0, storedHeldCycleMinimumInterval) * 1_000_000_000)
            if isAutoRepeat,
               minimum > 0,
               let last = lastAcceptedCycleNanoseconds,
               now >= last,
               now - last < minimum {
                return true
            }
            lastAcceptedCycleNanoseconds = now
            return false
        }
    }

    public func beginShortcutRecording(
        handler: @escaping @MainActor @Sendable (KeyCombo?) -> Void
    ) {
        configurationLock.withLock {
            shortcutRecordingHandler = handler
        }
    }

    public func endShortcutRecording() {
        configurationLock.withLock {
            shortcutRecordingHandler = nil
        }
    }

    public func start(delegate: KeyboardEventDelegate) -> Bool {
        if isRunning { return true }
        self.delegate = delegate

        let startupSignal = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else {
                startupSignal.signal()
                return
            }
            self.runEventTap(startupSignal: startupSignal)
        }
        thread.name = "com.thomplth.Debut.event-tap"
        thread.qualityOfService = Self.eventTapQualityOfService
        lifecycleLock.withLock {
            eventTapThread = thread
        }
        thread.start()

        guard startupSignal.wait(timeout: .now() + 2) == .success else {
            return false
        }
        return isRunning
    }

    private func runEventTap(startupSignal: DispatchSemaphore) {
        let eventMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)

        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let port = listensToSession
            ? CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: eventMask,
                callback: eventTapCallback,
                userInfo: selfPtr
            )
            : CFMachPortCreate(kCFAllocatorDefault, { _, _, _, _ in }, nil, nil)
        guard let tap = port else {
            startupSignal.signal()
            return
        }

        let runLoop = CFRunLoopGetCurrent()
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        lifecycleLock.withLock {
            self.eventTap = tap
            self.runLoopSource = source
            self.eventTapRunLoop = runLoop
        }
        CFRunLoopAddSource(runLoop, source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        lifecycleLock.withLock {
            storedEventTapRunsOnDedicatedThread = !Thread.isMainThread
            storedIsRunning = true
        }
        startupSignal.signal()

        CFRunLoopRun()

        CGEvent.tapEnable(tap: tap, enable: false)
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
        lifecycleLock.withLock {
            eventTap = nil
            runLoopSource = nil
            eventTapRunLoop = nil
            storedEventTapRunsOnDedicatedThread = false
            storedIsRunning = false
        }
    }

    public func stop() {
        let resources = lifecycleLock.withLock { (eventTap, eventTapRunLoop) }
        if let tap = resources.0 {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let runLoop = resources.1 {
            CFRunLoopStop(runLoop)
            CFRunLoopWakeUp(runLoop)
        }
        lifecycleLock.withLock {
            storedIsRunning = false
            eventTapThread = nil
        }
    }

    fileprivate func reenableEventTap(after type: CGEventType) {
        DiagnosticReporter.shared.report("keyboard_tap_reenabled", details: [
            "reason": type == .tapDisabledByTimeout ? "timeout" : "user_input",
        ])
        let tap = lifecycleLock.withLock { eventTap }
        if let tap {
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }

    func handleCGEvent(type: CGEventType, event: CGEvent) -> CGEvent? {
        handleCGEvent(type: type, event: event, deliverAsynchronously: false)
    }

    func handleCGEventFromTap(type: CGEventType, event: CGEvent) -> CGEvent? {
        handleCGEvent(type: type, event: event, deliverAsynchronously: true)
    }

    private func handleCGEvent(
        type: CGEventType,
        event: CGEvent,
        deliverAsynchronously: Bool
    ) -> CGEvent? {
        let performanceID = performanceRecorder.begin(.eventTap, sampleResources: false)
        defer { performanceRecorder.end(performanceID) }
        // Debut's own keystrokes, such as the native Switch to Desktop N it posts, are
        // addressed to macOS and must never be read back as the user's shortcut.
        if event.getIntegerValueField(.eventSourceUserData) == DesktopSwipeService.syntheticMarker {
            return event
        }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        if type == .flagsChanged,
           !event.flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl]) {
            onModifierPressed?()
        }

        // A release belongs to whoever received its press. The app already has this key down,
        // so holding the release back — as an overlay that opened mid-press used to — leaves
        // the key held for the whole session, and macOS turns its later presses into repeats.
        if type == .keyUp, passedKeysDown.remove(keyCode) != nil {
            publishDiagnostics(type: type, keyCode: keyCode, passed: true, consumedFreshPress: false)
            return event
        }
        let result = route(
            type: type,
            event: event,
            keyCode: keyCode,
            performanceID: performanceID,
            deliverAsynchronously: deliverAsynchronously
        )
        var consumedFreshPress = false
        if type == .keyDown {
            if result != nil {
                passedKeysDown.insert(keyCode)
            } else if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                // A fresh press Debut claimed; its release is Debut's too.
                passedKeysDown.remove(keyCode)
                consumedFreshPress = true
            }
        }
        publishDiagnostics(
            type: type,
            keyCode: keyCode,
            passed: result != nil,
            consumedFreshPress: consumedFreshPress
        )
        return result
    }

    private func publishDiagnostics(
        type: CGEventType,
        keyCode: Int64,
        passed: Bool,
        consumedFreshPress: Bool
    ) {
        let now = DispatchTime.now().uptimeNanoseconds
        let recordingKeys = configurationLock.withLock { shortcutRecordingKeysDown }
        let claims = KeyboardTapClaims(
            sessionActive: spaceManagerActive,
            sessionLocked: sessionLocked,
            sessionModifier: sessionPrimaryModifier?.rawValue,
            recordingKeys: recordingKeys,
            quickSwitchKeys: quickSwitchKeysDown,
            passedKeys: passedKeysDown
        )
        diagnosticsLock.withLock {
            publishedClaims = claims
            if consumedFreshPress { publishedConsumedPresses[keyCode, default: 0] += 1 }
            if type == .keyDown || type == .keyUp {
                let decision = LastKeyDecisions.Decision(passed: passed, uptimeNanoseconds: now)
                if type == .keyDown {
                    publishedLastKeys[keyCode, default: LastKeyDecisions()].down = decision
                } else {
                    publishedLastKeys[keyCode, default: LastKeyDecisions()].up = decision
                }
            }
        }
    }

    /// Which keys the tap is holding, which presses it has kept from the foreground app since
    /// launch, and each key's latest press and release decision, by virtual keycode. Typed text
    /// cannot be rebuilt from it: only the newest event per key is kept, not their sequence.
    public func diagnosticDetails() -> [String: String] {
        let (claims, consumed, lastKeys) = diagnosticsLock.withLock {
            (publishedClaims, publishedConsumedPresses, publishedLastKeys)
        }
        func codes(_ keys: Set<Int64>) -> String { keys.sorted().map(String.init).joined(separator: ",") }
        return [
            "sessionActive": "\(claims.sessionActive)",
            "sessionLocked": "\(claims.sessionLocked)",
            "sessionModifier": claims.sessionModifier.map { String($0, radix: 16) } ?? "none",
            "overlayVisible": "\(overlayVisible)",
            "recordingKeys": codes(claims.recordingKeys),
            "quickSwitchKeys": codes(claims.quickSwitchKeys),
            "passedKeys": codes(claims.passedKeys),
            "lastKeys": lastKeys.sorted { $0.key < $1.key }
                .map { "\($0.key):\($0.value.description)" }
                .joined(separator: ","),
            "consumedPresses": consumed.sorted { $0.key < $1.key }
                .map { "\($0.key)x\($0.value)" }
                .joined(separator: ","),
        ]
    }

    private func route(
        type: CGEventType,
        event: CGEvent,
        keyCode: Int64,
        performanceID: UUID,
        deliverAsynchronously: Bool
    ) -> CGEvent? {
        let flags = event.flags

        // A locked session outlives its modifier, so it ends with its overlay instead. A click,
        // a quick switch, or a dialog the overlay yielded to can close it without a key here.
        if sessionLocked, !overlayVisible {
            endSession()
            deliver(.cmdRelease, asynchronously: deliverAsynchronously)
        }

        // macOS drops events while it has the tap disabled, so a claimed press can lose its
        // release. A held key only ever repeats; a non-repeat key-down is a new physical press,
        // which proves the previous one ended. Settle what the missed release would have.
        if type == .keyDown, event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
            recoverMissedRelease(keyCode: keyCode, flags: flags, deliverAsynchronously: deliverAsynchronously)
        }

        if type == .keyUp,
           configurationLock.withLock({ shortcutRecordingKeysDown.remove(keyCode) != nil }) {
            return nil
        }

        if type == .keyDown {
            var recordingHandler: (@MainActor @Sendable (KeyCombo?) -> Void)?
            let consumeForRecording = configurationLock.withLock {
                if shortcutRecordingKeysDown.contains(keyCode) {
                    return true
                }
                guard let handler = shortcutRecordingHandler else { return false }
                shortcutRecordingHandler = nil
                shortcutRecordingKeysDown.insert(keyCode)
                recordingHandler = handler
                return true
            }
            if consumeForRecording {
                if let recordingHandler {
                    let combo: KeyCombo? = keyCode == Int64(kVK_Escape)
                        ? nil
                        : Self.keyCombo(keyCode: keyCode, flags: flags)
                    DispatchQueue.main.async {
                        recordingHandler(combo)
                    }
                }
                return nil
            }
        }

        // A feature can be disabled while its physical key is still held. Drain the
        // whole claimed press, including repeats, before returning that key to macOS.
        if type == .keyDown, quickSwitchKeysDown.contains(keyCode) { return nil }
        if type == .keyUp, quickSwitchKeysDown.remove(keyCode) != nil {
            return nil
        }
        if type == .keyUp,
           spaceManagerActive,
           !sessionLocked,
           sessionPrimaryModifier == nil,
           sessionTriggerKeyCode == keyCode {
            endSession()
            deliver(.cmdRelease, asynchronously: deliverAsynchronously)
            return nil
        }

        // A Space Manager session commits when its activation modifier is released.
        if type == .flagsChanged {
            if spaceManagerActive,
               !sessionLocked,
               let primaryModifier = sessionPrimaryModifier,
               !flags.contains(primaryModifier) {
                endSession()
                deliver(.cmdRelease, asynchronously: deliverAsynchronously)
                return nil
            }
            return event
        }

        // The open overlay owns its keyboard context. Global quick switch, desktop
        // navigation, and activation chords must not bypass a cleared session key.
        if spaceManagerActive && overlayVisible {
            return handleVisibleSessionKey(
                type: type,
                event: event,
                keyCode: keyCode,
                flags: flags,
                deliverAsynchronously: deliverAsynchronously
            )
        }

        if type == .keyDown,
           let action = configuredAction(keyCode: keyCode, flags: flags, scope: .global),
           action.movesFocusedWindowBetweenSpaces {
            // An ignored app's windows still live on real desktops, so the chord is claimed for
            // them too (KHA-839); only Debut's stage membership skips them.
            guard features.workspaceIsolation,
                  desktopNavigationAvailable,
                  !desktopNavigationBlocked()
            else { return event }
            if quickSwitchKeysDown.insert(keyCode).inserted {
                deliver(action.toKeyEvent(), asynchronously: deliverAsynchronously)
            }
            return nil
        }

        if type == .keyDown, features.effectiveControlArrows, desktopNavigationAvailable,
           flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]) == .maskControl,
           keyCode == Int64(kVK_LeftArrow) || keyCode == Int64(kVK_RightArrow) {
            // The Dock owns this shortcut while an overview is visible. Query only after the
            // exact chord matches so ordinary keyboard delivery never pays for a window scan.
            if desktopNavigationBlocked() { return event }
            if quickSwitchKeysDown.insert(keyCode).inserted {
                deliver(.switchAdjacentSpace(keyCode == Int64(kVK_RightArrow) ? 1 : -1),
                        asynchronously: deliverAsynchronously)
            }
            return nil
        }

        if type == .keyDown, features.effectiveNumberShortcuts {
            let quickSwitchConfiguration = configurationLock.withLock {
                (
                    storedQuickSwitchModifiers,
                    storedQuickSwitchSameApplicationModifiers
                )
            }
            let spacePosition = Self.quickSwitchSpacePosition(
                keyCode: keyCode,
                flags: flags,
                modifiers: quickSwitchConfiguration.0
            )
            let sameApplicationSpacePosition = Self.quickSwitchSpacePosition(
                keyCode: keyCode,
                flags: flags,
                modifiers: quickSwitchConfiguration.1
            )
            if let spacePosition = spacePosition ?? sameApplicationSpacePosition {
                if quickSwitchKeysDown.contains(keyCode) { return nil }
                if quickSwitchKeysDown.insert(keyCode).inserted {
                    let keyEvent: DebutKeyEvent = sameApplicationSpacePosition != nil
                        ? .switchToSpaceKeepingCurrentApplication(spacePosition)
                        : .switchToSpace(spacePosition)
                    deliver(keyEvent, asynchronously: deliverAsynchronously)
                }
                return nil
            }
        }

        if type == .keyDown {
            let combo = Self.keyCombo(keyCode: keyCode, flags: flags)
            if let id = applicationShortcuts.first(where: { $0.activeCombo == combo })?.id {
                if quickSwitchKeysDown.insert(keyCode).inserted {
                    deliver(.toggleApplication(id), asynchronously: deliverAsynchronously)
                }
                return nil
            }
        }

        if type == .keyDown,
           let globalAction = configuredAction(keyCode: keyCode, flags: flags, scope: .global) {
            if globalAction.quickSwitchPosition != nil { return event }
            if !features.workspaceIsolation,
               globalAction == .activateNextWindow || globalAction == .activatePreviousWindow {
                return event
            }

            if !features.optionTab, KeyAction.altTabActions.contains(globalAction) { return event }

            if globalAction.isOverlayActivation {
                beginSession(using: globalAction)
                let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                if shouldPaceHeldCycle(globalAction, isAutoRepeat: isAutoRepeat) { return nil }
                let keyEvent = globalAction.toKeyEvent(autoRepeat: isAutoRepeat)
                let presentation = !isAutoRepeat && !overlayVisible
                    ? overlayPresentationRecorder.begin(
                        configuredDelayMilliseconds: 0,
                        eventTimestamp: event.timestamp
                    )
                    : nil
                if let presentation {
                    performanceRecorder.updateTraceID(
                        presentation.traceID,
                        for: performanceID
                    )
                }
                deliver(
                    keyEvent,
                    asynchronously: deliverAsynchronously,
                    overlayPresentation: presentation
                )
                return nil
            }
        }

        // A session can remain active after Esc closes its overlay. Global activation
        // chords above can reopen it; otherwise leave input with the foreground app.
        return event
    }

    private func recoverMissedRelease(
        keyCode: Int64,
        flags: CGEventFlags,
        deliverAsynchronously: Bool
    ) {
        let recordingClaim = configurationLock.withLock {
            shortcutRecordingKeysDown.remove(keyCode) != nil
        }
        let quickSwitchClaim = quickSwitchKeysDown.remove(keyCode) != nil
        if recordingClaim || quickSwitchClaim {
            DiagnosticReporter.shared.report("keyboard_claim_recovered", details: [
                "keyCode": "\(keyCode)",
                "claim": recordingClaim ? "shortcut_recording" : "quick_switch",
            ])
        }

        // The same applies to the session's modifier: a keystroke without it means it was
        // released unseen, and an overlay left to own the keyboard would swallow typing.
        if spaceManagerActive,
           !sessionLocked,
           let primaryModifier = sessionPrimaryModifier,
           !flags.contains(primaryModifier) {
            endSession()
            DiagnosticReporter.shared.report("keyboard_session_release_recovered")
            deliver(.cmdRelease, asynchronously: deliverAsynchronously)
        }
    }

    private func endSession() {
        spaceManagerActive = false
        sessionLocked = false
        sessionPrimaryModifier = nil
        sessionTriggerKeyCode = nil
    }

    private func beginSession(using action: KeyAction) {
        guard !spaceManagerActive,
              let combo = keyBindings.combo(for: action)
        else { return }
        spaceManagerActive = true
        sessionPrimaryModifier = Self.primaryModifier(for: combo)
        sessionTriggerKeyCode = sessionPrimaryModifier == nil ? Int64(combo.keyCode) : nil
    }

    private func configuredAction(
        keyCode: Int64,
        flags: CGEventFlags,
        scope: ShortcutScope
    ) -> KeyAction? {
        let combo = Self.keyCombo(keyCode: keyCode, flags: flags)
        return keyBindings.action(for: combo, scope: scope)
    }

    private func configuredSessionAction(
        keyCode: Int64,
        flags: CGEventFlags
    ) -> KeyAction? {
        var relativeFlags = flags
        if let primaryModifier = sessionPrimaryModifier {
            relativeFlags.remove(primaryModifier)
        }
        return configuredAction(keyCode: keyCode, flags: relativeFlags, scope: .session)
    }

    private func handleVisibleSessionKey(
        type: CGEventType,
        event: CGEvent,
        keyCode: Int64,
        flags: CGEventFlags,
        deliverAsynchronously: Bool
    ) -> CGEvent? {
        let sessionAction = configuredSessionAction(keyCode: keyCode, flags: flags)

        // Keep native quit and close shortcuts available unless assigned in this session.
        let shortcutFlags = flags.intersection([
            .maskCommand, .maskAlternate, .maskControl, .maskShift,
        ])
        if (keyCode == Int64(kVK_ANSI_Q) || keyCode == Int64(kVK_ANSI_W)),
           shortcutFlags == .maskCommand,
           sessionAction == nil {
            return event
        }

        // Consume both halves; dispatch only the configured key-down command.
        guard type == .keyDown, let sessionAction else { return nil }
        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if sessionAction == .lockOverlay, isAutoRepeat { return nil }
        if sessionLocked, sessionAction == .lockOverlay || sessionAction == .dismissOverlay {
            endSession()
            quickSwitchKeysDown.insert(keyCode)
            deliver(
                sessionAction == .lockOverlay ? .cmdRelease : .escape,
                asynchronously: deliverAsynchronously
            )
            return nil
        }
        if sessionAction == .lockOverlay { sessionLocked = true }
        if shouldPaceHeldCycle(sessionAction, isAutoRepeat: isAutoRepeat) { return nil }
        deliver(
            sessionAction.toKeyEvent(autoRepeat: isAutoRepeat),
            asynchronously: deliverAsynchronously
        )
        return nil
    }

    private static func keyCombo(keyCode: Int64, flags: CGEventFlags) -> KeyCombo {
        KeyCombo(
            keyCode: Int(keyCode),
            command: flags.contains(.maskCommand),
            control: flags.contains(.maskControl),
            shift: flags.contains(.maskShift),
            option: flags.contains(.maskAlternate)
        )
    }

    private static func primaryModifier(for combo: KeyCombo) -> CGEventFlags? {
        if combo.command { return .maskCommand }
        if combo.control { return .maskControl }
        if combo.option { return .maskAlternate }
        if combo.shift { return .maskShift }
        return nil
    }

    private func deliver(
        _ event: DebutKeyEvent,
        asynchronously: Bool,
        overlayPresentation: OverlayPresentationContext? = nil
    ) {
        if event == .cmdRelease {
            configurationLock.withLock { storedReleasesDelivered &+= 1 }
        }
        let deliveryID = performanceRecorder.begin(
            .mainQueueDelivery,
            traceID: overlayPresentation?.traceID,
            sampleResources: false
        )
        if asynchronously {
            DispatchQueue.main.async(
                qos: Self.deliveryQualityOfService,
                flags: .enforceQoS
            ) { [weak self] in
                _ = self?.performanceRecorder.end(deliveryID)
                if let overlayPresentation {
                    self?.overlayPresentationRecorder.mark(
                        .mainActorDequeued,
                        for: overlayPresentation
                    )
                }
                self?.delegate?.handleKeyEvent(
                    event,
                    overlayPresentation: overlayPresentation
                )
            }
        } else {
            _ = performanceRecorder.end(deliveryID)
            if let overlayPresentation {
                overlayPresentationRecorder.mark(.mainActorDequeued, for: overlayPresentation)
            }
            delegate?.handleKeyEvent(event, overlayPresentation: overlayPresentation)
        }
    }

    /// Maps an exact configured-modifier + number-row shortcut to space positions 1-9.
    static func quickSwitchSpacePosition(
        keyCode: Int64,
        flags: CGEventFlags,
        modifiers: ShortcutModifiers = .control
    ) -> Int? {
        guard modifiers != .disabled else { return nil }
        let shortcutFlags = flags.intersection([
            .maskCommand, .maskControl, .maskAlternate, .maskShift,
        ])
        var expectedFlags: CGEventFlags = []
        if modifiers.command { expectedFlags.insert(.maskCommand) }
        if modifiers.control { expectedFlags.insert(.maskControl) }
        if modifiers.shift { expectedFlags.insert(.maskShift) }
        if modifiers.option { expectedFlags.insert(.maskAlternate) }
        guard shortcutFlags == expectedFlags else { return nil }

        switch Int(keyCode) {
        case kVK_ANSI_1: return 1
        case kVK_ANSI_2: return 2
        case kVK_ANSI_3: return 3
        case kVK_ANSI_4: return 4
        case kVK_ANSI_5: return 5
        case kVK_ANSI_6: return 6
        case kVK_ANSI_7: return 7
        case kVK_ANSI_8: return 8
        case kVK_ANSI_9: return 9
        default: return nil
        }
    }
}

/// Whether the tap passed or consumed a key's latest press and release, and when on the
/// uptime clock, so a release Debut kept from an app that saw the press stands out.
private struct LastKeyDecisions: CustomStringConvertible {
    struct Decision {
        let passed: Bool
        let uptimeNanoseconds: UInt64

        var text: String {
            let seconds = String(format: "%.3f", Double(uptimeNanoseconds) / 1_000_000_000)
            return "\(passed ? "passed" : "consumed")@\(seconds)"
        }
    }

    var down: Decision?
    var up: Decision?

    var description: String {
        [down.map { "down=\($0.text)" }, up.map { "up=\($0.text)" }]
            .compactMap { $0 }
            .joined(separator: "/")
    }
}

private struct KeyboardTapClaims {
    var sessionActive = false
    var sessionLocked = false
    var sessionModifier: UInt64?
    var recordingKeys: Set<Int64> = []
    var quickSwitchKeys: Set<Int64> = []
    var passedKeys: Set<Int64> = []
}

private func eventTapCallback(
    proxy: CGEventTapProxy,
    type: CGEventType,
    event: CGEvent,
    userInfo: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    guard let userInfo else { return Unmanaged.passUnretained(event) }

    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        let service = Unmanaged<EventTapKeyboardService>.fromOpaque(userInfo).takeUnretainedValue()
        service.reenableEventTap(after: type)
        return Unmanaged.passUnretained(event)
    }

    let service = Unmanaged<EventTapKeyboardService>.fromOpaque(userInfo).takeUnretainedValue()
    if let result = service.handleCGEventFromTap(type: type, event: event) {
        return Unmanaged.passUnretained(result)
    }
    return nil
}
