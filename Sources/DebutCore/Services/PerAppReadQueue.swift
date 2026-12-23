import Foundation

/// Runs the reads and registrations each app has to answer away from the main queue, one at a
/// time per app and in order. An app that stops answering delays only itself, and holds one worker
/// however many of its windows are waiting. Every method belongs to the main queue.
final class PerAppReadQueue: @unchecked Sendable {
    typealias Read = @Sendable () -> @Sendable () -> Void
    typealias Scheduler = (_ read: @escaping Read) -> Void

    private struct Waiting {
        let key: AnyHashable?
        let read: Read
    }

    private let schedule: Scheduler
    private var waitingByRunningPID: [pid_t: [Waiting]] = [:]

    init(schedule: @escaping Scheduler) {
        self.schedule = schedule
    }

    /// A read that shares its key with one still waiting is dropped: the waiting one has not asked
    /// the app yet, so it returns the newer answer too.
    func enqueue(for pid: pid_t, key: AnyHashable? = nil, _ read: @escaping Read) {
        // AppKit answers Debut's own Accessibility requests on the main queue, so one sent from a
        // worker waits on main, and hung the app in KHA-856.
        guard pid != ProcessInfo.processInfo.processIdentifier else {
            read()()
            return
        }
        guard let waiting = waitingByRunningPID[pid] else {
            waitingByRunningPID[pid] = []
            run(read, for: pid)
            return
        }
        if let key, waiting.contains(where: { $0.key == key }) { return }
        waitingByRunningPID[pid] = waiting + [Waiting(key: key, read: read)]
    }

    private func run(_ read: @escaping Read, for pid: pid_t) {
        schedule {
            let apply = read()
            return {
                apply()
                self.runNext(for: pid)
            }
        }
    }

    private func runNext(for pid: pid_t) {
        guard var waiting = waitingByRunningPID[pid], !waiting.isEmpty else {
            waitingByRunningPID.removeValue(forKey: pid)
            return
        }
        let next = waiting.removeFirst()
        waitingByRunningPID[pid] = waiting
        run(next.read, for: pid)
    }
}
