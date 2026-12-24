import Carbon.HIToolbox
import Foundation

private typealias SecureInputNotifyProc = @convention(c) (
    UInt32, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer?
) -> Void

private let registerNotifyProc: (@convention(c) (
    SecureInputNotifyProc?, Int, UnsafeMutableRawPointer?
) -> Int32)? = skyLightSymbol("SLSRegisterNotifyProc")

private let secureInputDidChange: SecureInputNotifyProc = { _, _, _, _ in
    DispatchQueue.main.async {
        NotificationCenter.default.post(name: .debutSecureInputMayHaveChanged, object: nil)
    }
}

extension Notification.Name {
    static let debutSecureInputMayHaveChanged = Notification.Name("debutSecureInputMayHaveChanged")
}

/// While any process has Secure Input on, macOS keeps key presses from every event tap, yet Debut's
/// tap still reads as enabled. Without a word from Debut its shortcuts look broken (KHA-1557).
@MainActor
final class ShortcutBlockMonitor {
    /// Longer than most passwords take to type, so an ordinary sign-in shows nothing.
    static let settlingTime: TimeInterval = 5
    private static let secureInputTurnedOn = 752
    private static let secureInputTurnedOff = 753

    var onBlockedChanged: ((Bool) -> Void)?
    var onAttemptWhileBlocked: (() -> Void)?

    private let isSecureInputOn: () -> Bool
    private let now: () -> TimeInterval
    private let schedule: (TimeInterval, DispatchWorkItem) -> Void
    private let report: (String, [String: String]) -> Void
    private var secureInputSince: TimeInterval?
    private var settling: DispatchWorkItem?
    private var isBlocked = false
    private var attempted = false
    private var observer: NSObjectProtocol?

    init(
        isSecureInputOn: @escaping () -> Bool = { IsSecureEventInputEnabled() },
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        schedule: @escaping (TimeInterval, DispatchWorkItem) -> Void = {
            DispatchQueue.main.asyncAfter(deadline: .now() + $0, execute: $1)
        },
        report: @escaping (String, [String: String]) -> Void
    ) {
        self.isSecureInputOn = isSecureInputOn
        self.now = now
        self.schedule = schedule
        self.report = report
    }

    /// - Returns: the WindowServer events subscribed to, empty when SkyLight is unavailable.
    @discardableResult
    func start(
        subscribe: ([Int]) -> [Int] = { events in
            guard let registerNotifyProc else { return [] }
            return events.filter { registerNotifyProc(secureInputDidChange, $0, nil) == 0 }
        }
    ) -> [Int] {
        observer = NotificationCenter.default.addObserver(
            forName: .debutSecureInputMayHaveChanged, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.secureInputMayHaveChanged() }
        }
        let subscribed = subscribe([Self.secureInputTurnedOn, Self.secureInputTurnedOff])
        secureInputMayHaveChanged()
        return subscribed
    }

    func secureInputMayHaveChanged() {
        let isOn = isSecureInputOn()
        guard isOn != (secureInputSince != nil) else { return }
        isOn ? begin() : end()
    }

    func modifierPressed() {
        guard isBlocked, !attempted else { return }
        attempted = true
        onAttemptWhileBlocked?()
    }

    private func begin() {
        secureInputSince = now()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.settle() }
        }
        settling = work
        schedule(Self.settlingTime, work)
    }

    private func settle() {
        isBlocked = true
        report("shortcuts_blocked", [:])
        onBlockedChanged?(true)
    }

    private func end() {
        let seconds = now() - (secureInputSince ?? now())
        settling?.cancel()
        settling = nil
        secureInputSince = nil
        guard isBlocked else { return }
        report("shortcuts_unblocked", [
            "attempted": "\(attempted)",
            "seconds": String(format: "%.1f", seconds),
        ])
        isBlocked = false
        attempted = false
        onBlockedChanged?(false)
    }
}
