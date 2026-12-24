import AppKit
import CoreGraphics
import DockGlass
import SwiftUI

/// What the pill at the top of a display can say.
public protocol HeaderPillContent: Sendable {
    var title: String { get }
    var accessibilityLabel: String { get }
}

/// Names no app: macOS reports whichever app is in front as the one holding Secure Input, even when
/// a background process turned it on.
struct ShortcutsBlockedNotice: HeaderPillContent {
    let title = "Shortcuts blocked by an app’s password field"
    var accessibilityLabel: String { title }
}

/// A desktop movement macOS has confirmed, reduced to the copy and display placement the
/// transient indicator needs. Positions are one-based at this boundary so neither the view nor
/// accessibility has to reinterpret a desktop index.
public struct DesktopSwitchIndicatorPresentation: Equatable, HeaderPillContent {
    public let stackID: String
    public let displayID: CGDirectDisplayID?
    public let displayName: String
    public let desktopPosition: Int
    public let desktopCount: Int

    public init(
        stackID: String,
        displayID: CGDirectDisplayID?,
        displayName: String,
        desktopPosition: Int,
        desktopCount: Int
    ) {
        self.stackID = stackID
        self.displayID = displayID
        self.displayName = displayName
        self.desktopPosition = desktopPosition
        self.desktopCount = desktopCount
    }

    public var title: String { "Desktop \(desktopPosition) of \(desktopCount)" }

    public var accessibilityLabel: String {
        "\(displayName), desktop \(desktopPosition) of \(desktopCount)"
    }
}

/// Holds the last desktop identity WindowServer confirmed. The SpaceManager is intentionally not
/// the baseline: Debut updates that model optimistically when it requests a switch, before the
/// Dock has moved, which would make the eventual confirmation look unchanged.
struct DesktopSwitchIndicatorTracker {
    private var confirmedDesktopIDs: [String: CGSSpaceID] = [:]

    mutating func seed(with topology: SpaceTopology) {
        confirmedDesktopIDs = Self.desktopIDs(in: topology)
    }

    mutating func recordConfirmedChanges(
        in topology: SpaceTopology
    ) -> [DesktopSwitchIndicatorPresentation] {
        let previous = confirmedDesktopIDs
        confirmedDesktopIDs = Self.desktopIDs(in: topology)

        return topology.stacks.compactMap { stack in
            guard let currentID = stack.currentDesktopID,
                  let previousID = previous[stack.id],
                  currentID != previousID,
                  let index = stack.desktopIDs.firstIndex(of: currentID)
            else { return nil }
            return DesktopSwitchIndicatorPresentation(
                stackID: stack.id,
                displayID: stack.displayID,
                displayName: stack.displayName,
                desktopPosition: index + 1,
                desktopCount: stack.desktopIDs.count
            )
        }
    }

    private static func desktopIDs(in topology: SpaceTopology) -> [String: CGSSpaceID] {
        topology.stacks.reduce(into: [:]) { result, stack in
            result[stack.id] = stack.currentDesktopID
        }
    }
}

public enum DesktopSwitchIndicatorPolicy {
    public static func presentations(
        for changes: [DesktopSwitchIndicatorPresentation],
        isEnabled: Bool,
        overlayVisible: Bool
    ) -> [DesktopSwitchIndicatorPresentation] {
        guard isEnabled, !overlayVisible else { return [] }
        return changes
    }
}

public struct DesktopSwitchIndicatorView: View {
    public let presentation: any HeaderPillContent
    public let glassStyle: GlassStyle
    public let dockGlassStyle: DockGlassStyle
    /// The window titles' halo, so the label stays as legible over clear glass as they are.
    public let haloStrength: Double
    public let haloSize: CGFloat

    public init(
        presentation: any HeaderPillContent,
        glassStyle: GlassStyle,
        dockGlassStyle: DockGlassStyle = .native,
        haloStrength: Double = 0,
        haloSize: CGFloat = CGFloat(AppSettings.defaultTitleHaloSize)
    ) {
        self.presentation = presentation
        self.glassStyle = glassStyle
        self.dockGlassStyle = dockGlassStyle
        self.haloStrength = haloStrength
        self.haloSize = haloSize
    }

    public var body: some View {
        Text(presentation.title)
            .font(.system(.callout, design: .rounded, weight: .semibold))
            .monospacedDigit()
            .titleHalo(strength: haloStrength, size: haloSize)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .modifier(OverlayGlassCapsuleModifier(
                glassStyle: glassStyle,
                dockGlassStyle: dockGlassStyle
            ))
            .accessibilityLabel(presentation.accessibilityLabel)
    }
}

/// The hosted indicator plus the inset its glass needs to render, named so the panel can keep
/// one hosting view and swap its root instead of rebuilding the glass on every hop.
struct DesktopSwitchIndicatorPanelContent: View {
    let presentation: any HeaderPillContent
    let glassStyle: GlassStyle
    let dockGlassStyle: DockGlassStyle
    let haloStrength: Double
    let haloSize: CGFloat

    var body: some View {
        DesktopSwitchIndicatorView(
            presentation: presentation,
            glassStyle: glassStyle,
            dockGlassStyle: dockGlassStyle,
            haloStrength: haloStrength,
            haloSize: haloSize
        )
            .padding(DesktopSwitchIndicatorWindow.glassRenderingInset)
    }
}

/// A small nonactivating panel that shares the stage overlay's top-center header position. A
/// generation guards its delayed dismissal so another confirmed hop can replace the label and
/// restart the one-second dwell without an older timer hiding it. A hop that lands while the
/// panel is still on screen, dwelling or fading out, updates the label in place and fades back
/// up from wherever it is; restarting from zero is what made consecutive hops flash.
@MainActor
public final class DesktopSwitchIndicatorWindow: NSPanel {
    public static let visibleDuration: TimeInterval = 1.0
    public static let fadeDuration: TimeInterval = 0.15
    public static let topPadding: CGFloat = 18
    public static let glassRenderingInset: CGFloat = 12

    private var presentationGeneration: UInt = 0
    private var dismissal: DispatchWorkItem?
    private var hostingView: NSHostingView<DesktopSwitchIndicatorPanelContent>?

    public init() {
        super.init(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        hidesOnDeactivate = false
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
    }

    public static func frame(
        screenFrame: CGRect,
        topContentInset: CGFloat,
        panelSize: CGSize
    ) -> CGRect {
        CGRect(
            x: screenFrame.midX - panelSize.width / 2,
            y: screenFrame.maxY - topContentInset - topPadding - panelSize.height
                + glassRenderingInset,
            width: panelSize.width,
            height: panelSize.height
        )
    }

    @discardableResult
    func beginPresentation() -> UInt {
        dismissal?.cancel()
        presentationGeneration &+= 1
        return presentationGeneration
    }

    public func present(
        _ presentation: any HeaderPillContent,
        on screen: NSScreen,
        glassStyle: GlassStyle,
        dockGlassStyle: DockGlassStyle = .native,
        haloStrength: Double = 0,
        haloSize: CGFloat = CGFloat(AppSettings.defaultTitleHaloSize),
        visibleDuration: TimeInterval = visibleDuration
    ) {
        let generation = beginPresentation()
        let content = DesktopSwitchIndicatorPanelContent(
            presentation: presentation,
            glassStyle: glassStyle,
            dockGlassStyle: dockGlassStyle,
            haloStrength: haloStrength,
            haloSize: haloSize
        )
        let isOnScreen = isVisible
        let hostingView: NSHostingView<DesktopSwitchIndicatorPanelContent>
        if isOnScreen, let existing = self.hostingView {
            existing.rootView = content
            hostingView = existing
        } else {
            hostingView = NSHostingView(rootView: content)
            self.hostingView = hostingView
        }
        let fittingSize = hostingView.fittingSize
        let size = CGSize(
            width: max(1, fittingSize.width),
            height: max(1, fittingSize.height)
        )
        setFrame(Self.frame(
            screenFrame: screen.frame,
            topContentInset: screen.overlayTopContentInset,
            panelSize: size
        ), display: false)
        hostingView.frame = CGRect(origin: .zero, size: size)
        if contentView !== hostingView { contentView = hostingView }

        if !isOnScreen { alphaValue = 0 }
        orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animator().alphaValue = 1
        }

        let work = DispatchWorkItem { [weak self] in
            _ = self?.dismissIfCurrent(generation: generation, animated: true)
        }
        dismissal = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(0, visibleDuration),
            execute: work
        )
    }

    @discardableResult
    func dismissIfCurrent(generation: UInt, animated: Bool) -> Bool {
        guard generation == presentationGeneration else { return false }
        dismissal?.cancel()
        dismissal = nil
        guard animated else {
            alphaValue = 0
            orderOut(nil)
            contentView = nil
            hostingView = nil
            return true
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = Self.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            DispatchQueue.main.async {
                guard let self, self.presentationGeneration == generation else { return }
                self.orderOut(nil)
                self.contentView = nil
                self.hostingView = nil
            }
        }
        return true
    }

    public func hideImmediately() {
        _ = dismissIfCurrent(generation: presentationGeneration, animated: false)
    }
}
