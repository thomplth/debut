import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import DebutCore

@MainActor
private final class SecureInputFixture {
    var isOn = false
    var now: TimeInterval = 100
    var reports: [(event: String, details: [String: String])] = []
    var blockedChanges: [Bool] = []
    var attempts = 0
    private var scheduled: [(due: TimeInterval, work: DispatchWorkItem)] = []

    lazy var monitor: ShortcutBlockMonitor = {
        let monitor = ShortcutBlockMonitor(
            isSecureInputOn: { [unowned self] in isOn },
            now: { [unowned self] in now },
            schedule: { [unowned self] delay, work in scheduled.append((now + delay, work)) },
            report: { [unowned self] event, details in reports.append((event, details)) }
        )
        monitor.onBlockedChanged = { [unowned self] in blockedChanges.append($0) }
        monitor.onAttemptWhileBlocked = { [unowned self] in attempts += 1 }
        return monitor
    }()

    func turn(on: Bool) {
        isOn = on
        monitor.secureInputMayHaveChanged()
    }

    func wait(_ seconds: TimeInterval) {
        now += seconds
        let due = scheduled.filter { $0.due <= now }
        scheduled.removeAll { $0.due <= now }
        for item in due where !item.work.isCancelled { item.work.perform() }
    }
}

@Suite("Blocked shortcuts")
@MainActor
struct ShortcutBlockMonitorTests {
    private let settling = ShortcutBlockMonitor.settlingTime

    @Test("Typing a password says nothing")
    func shortSecureInputIsQuiet() {
        let fixture = SecureInputFixture()
        fixture.turn(on: true)
        fixture.wait(settling - 1)
        fixture.monitor.modifierPressed()
        fixture.turn(on: false)
        fixture.wait(settling)

        #expect(fixture.blockedChanges.isEmpty)
        #expect(fixture.attempts == 0)
        #expect(fixture.reports.isEmpty)
    }

    @Test("Shortcuts count as blocked once Secure Input stays on, until it goes off")
    func lastingSecureInputBlocks() {
        let fixture = SecureInputFixture()
        fixture.turn(on: true)
        fixture.wait(settling)
        #expect(fixture.blockedChanges == [true])

        fixture.wait(60)
        fixture.turn(on: false)
        #expect(fixture.blockedChanges == [true, false])
    }

    @Test("Secure Input that was already on at launch blocks shortcuts too")
    func alreadyOnAtLaunch() {
        let fixture = SecureInputFixture()
        fixture.isOn = true
        fixture.monitor.start(subscribe: { _ in [] })
        fixture.wait(settling)
        #expect(fixture.blockedChanges == [true])
    }

    @Test("The first reach for a shortcut in a block is answered once")
    func attemptIsAnsweredOncePerBlock() {
        let fixture = SecureInputFixture()
        fixture.turn(on: true)
        fixture.wait(settling)
        #expect(fixture.attempts == 0)
        fixture.monitor.modifierPressed()
        fixture.monitor.modifierPressed()
        #expect(fixture.attempts == 1)

        fixture.turn(on: false)
        fixture.monitor.modifierPressed()
        #expect(fixture.attempts == 1)

        fixture.turn(on: true)
        fixture.wait(settling)
        fixture.monitor.modifierPressed()
        #expect(fixture.attempts == 2)
    }

    @Test("A second app turning Secure Input on or off does not restart the block")
    func overlappingHolders() {
        let fixture = SecureInputFixture()
        fixture.turn(on: true)
        fixture.wait(settling - 1)
        fixture.turn(on: true)
        fixture.wait(1)
        #expect(fixture.blockedChanges == [true])
        fixture.monitor.secureInputMayHaveChanged()
        #expect(fixture.blockedChanges == [true])
    }

    @Test("A password typed right after another does not inherit its waiting time")
    func consecutiveShortHoldsAreSeparate() {
        let fixture = SecureInputFixture()
        fixture.turn(on: true)
        fixture.wait(settling - 1)
        fixture.turn(on: false)
        fixture.turn(on: true)
        fixture.wait(settling - 1)
        #expect(fixture.blockedChanges.isEmpty)
    }

    @Test("Each block is recorded with how long it lasted and whether the user ran into it")
    func recordsDuration() {
        let fixture = SecureInputFixture()
        fixture.turn(on: true)
        fixture.wait(settling)
        #expect(fixture.reports.map(\.event) == ["shortcuts_blocked"])
        fixture.monitor.modifierPressed()
        fixture.wait(358)
        fixture.turn(on: false)

        #expect(fixture.reports.map(\.event) == ["shortcuts_blocked", "shortcuts_unblocked"])
        #expect(fixture.reports.last?.details["seconds"] == "363.0")
        #expect(fixture.reports.last?.details["attempted"] == "true")
    }

    @Test("The tap announces a pressed Command, Option or Control, and neither Shift nor a release")
    func tapAnnouncesModifiers() throws {
        let service = EventTapKeyboardService(listensToSession: false)
        let presses = PressCounter()
        service.onModifierPressed = { presses.add() }

        for (flags, expected) in [
            (CGEventFlags.maskShift, 0), (.maskAlternate, 1), ([], 1), (.maskCommand, 2), (.maskControl, 3),
        ] as [(CGEventFlags, Int)] {
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Option), keyDown: true))
            event.type = .flagsChanged
            event.flags = flags
            _ = service.handleCGEvent(type: .flagsChanged, event: event)
            #expect(presses.count == expected)
        }
    }

    @Test("The status menu names the block only while there is one")
    func statusMenuItem() throws {
        let menu = AppDelegate.makeStatusMenu(target: nil)
        let item = try #require(menu.items.first { $0.title == ShortcutsBlockedNotice().title })
        #expect(item.isHidden)
        AppDelegate.showShortcutsBlocked(true, in: menu)
        #expect(!item.isHidden)
        #expect(!item.isEnabled)
        AppDelegate.showShortcutsBlocked(false, in: menu)
        #expect(menu.items.filter { !$0.isHidden }.first?.title == "Features")
    }

    @Test("The menu bar mark dims while shortcuts are blocked and says why")
    func menuBarMarkDims() throws {
        let button = NSStatusBarButton()
        DebutGlyph.installMenuBarIcon(in: button)
        let icon = try #require(button.subviews.first)

        DebutGlyph.setMenuBarIcon(in: button, blockedBy: ShortcutsBlockedNotice())
        #expect(icon.alphaValue < 0.5)
        #expect(button.accessibilityLabel() == "Debut, \(ShortcutsBlockedNotice().title)")
        #expect(button.toolTip == ShortcutsBlockedNotice().title)

        DebutGlyph.setMenuBarIcon(in: button, blockedBy: nil)
        #expect(icon.alphaValue == 1)
        #expect(button.accessibilityLabel() == "Debut")
        #expect(button.toolTip == nil)
    }
}

private final class PressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    var count: Int { lock.withLock { stored } }
    func add() { lock.withLock { stored += 1 } }
}
