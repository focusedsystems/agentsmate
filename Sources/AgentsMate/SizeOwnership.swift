#if os(macOS)
import AppKit
import CoreGraphics

/// Which terminal sets a session's size: the ones on the Mac the person is using.
///
/// A session (a Claude background session, a tmux window, a Codex run, any of
/// them reached over ssh) has one size however many terminals show it, and it
/// redraws at the size the last terminal sent. When every terminal sent its own
/// size, two Macs showing one session took turns: each redraw came out at the
/// other Mac's size, drawn small in a corner, and the pane flickered.
///
/// The rule is that the Mac in use wins. A terminal sends a size only while
/// its Mac has had keyboard or mouse input in the last ``recentInput`` seconds;
/// on a Mac nobody is using, terminals send nothing and show the session at the
/// size it has. When the person comes back to a Mac (this app comes forward, or
/// gets a key or click after ``quietBeforeHandOver`` seconds without one), every
/// terminal it has on screen takes the size once, and the session redraws at it.
/// Nothing is sent on a timer, and a size equal to the last one sent is not sent.
///
/// The rule holds on each Mac's own terminal, before anything leaves it, so an
/// attach over ssh follows it the same way: ssh passes on only the sizes its
/// terminal is given.
@MainActor
public final class SizeOwnership {
    public static let shared = SizeOwnership(watchesThisApp: true)

    /// Input more recent than this makes this Mac the one in use.
    public static let recentInput: TimeInterval = 60
    /// Input more recent than this lets a terminal on screen take back a size another terminal set, so a person
    /// reading without touching anything still sees the session at this Mac's size.
    public static let recentUse: TimeInterval = 600
    /// A key or click after this long without one in this app takes every session's size again.
    public static let quietBeforeHandOver: TimeInterval = 5

    /// Seconds since the last key or mouse input anywhere on this Mac, as the window server counts it.
    public var secondsSinceInput: () -> TimeInterval = {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }
    public var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    private let viewers = NSHashTable<AgentProcessTerminalView>.weakObjects()
    private var lastInput: TimeInterval = -.infinity
    private let watchesThisApp: Bool
    private var watching = false
    private var monitor: Any?

    public init() { watchesThisApp = false }
    private init(watchesThisApp: Bool) { self.watchesThisApp = watchesThisApp }

    /// Whether this Mac is the one in use, so its terminals may size their sessions.
    public var isActiveDevice: Bool { secondsSinceInput() < Self.recentInput }

    func register(_ viewer: AgentProcessTerminalView) {
        viewers.add(viewer)
        watchThisApp()
    }

    /// A key or click in this app, or the app coming forward. After a quiet spell every terminal takes its size,
    /// even one whose size is unchanged, since another Mac may have sized the session meanwhile; otherwise only a
    /// size held back while the Mac was not in use goes out.
    public func noteInput() {
        let t = now()
        let quiet = t - lastInput >= Self.quietBeforeHandOver
        lastInput = t
        for viewer in viewers.allObjects { viewer.takeSize(force: quiet) }
    }

    private func watchThisApp() {
        guard watchesThisApp, !watching, NSApp != nil else { return }
        watching = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
            MainActor.assumeIsolated { SizeOwnership.shared.noteInput() }
            return event
        }
        let center = NotificationCenter.default
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SizeOwnership.shared.noteInput() }
        }
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { SizeOwnership.shared.noteInput() }
        }
    }
}
#endif
