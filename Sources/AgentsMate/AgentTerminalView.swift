import AppKit
import AgentsMateStatus
import SwiftTerm

/// SwiftTerm's view with what a lane list needs: the app's light or dark
/// appearance followed and reported to the program, the list's shortcuts
/// caught while it has focus, Terminal's editing keys, and drops typed in.
open class AgentTerminalView: LocalProcessTerminalView {
    /// Answers a shortcut pressed while the terminal has focus. Returns
    /// whether it was handled; an unhandled one goes on to the menus.
    public var onShortcut: ((TerminalShortcut) -> Bool)?
    /// Called when the person clicks in the terminal, types into it or pastes into it.
    var onUserInteraction: (() -> Void)?
    /// Turns a key press into a shortcut under the person's bindings; nil
    /// uses the built-in keys.
    public var shortcutResolver: ((NSEvent) -> TerminalShortcut?)?
    /// Called after each chunk of output is drawn.
    public var onOutput: (() -> Void)?
    /// Called with the session id when the screen shows Claude Code refusing
    /// to resume a conversation that is running in the background. Once per
    /// refusal: it is called again only after the message has left the screen.
    var onBackgroundSessionRefusal: ((String) -> Void)?
    /// Called with whether the screen is Codex's lock screen, each time that
    /// changes. See ``CodexLockScreen``.
    var onCodexLockChange: ((Bool) -> Void)?
    private var lockCheck: DispatchWorkItem?
    private var lockShown = false
    private var refusalCheck: DispatchWorkItem?
    private var refusalShown: String?
    static let refusalSettleDelay: TimeInterval = 0.4
    /// Cleans text before it is typed in as a paste. The default keeps
    /// newlines and tabs and drops every other control character.
    public var pasteSanitizer: (String) -> String = ShellQuote.pasteSafe
    /// Answers a ⌘-clicked link: an OSC 8 hyperlink, or a plain http or
    /// https URL printed in the terminal. Returns whether it was handled;
    /// an unhandled http, https or mailto link opens in the default app,
    /// and any other scheme is dropped.
    public var onOpenLink: ((URL) -> Bool)?
    /// Where Copy, Paste and a program's clipboard writes go. Tests use a
    /// pasteboard of their own.
    public var pasteboard: NSPasteboard = .general
    /// The ssh destination of the Mac this lane runs on, when that is not
    /// this Mac, for a Mac with no hosts registry, where images paste as
    /// they always did: uploaded there, else Ctrl+V.
    public var remoteHost: String?
    /// Where an image paste is configured to go, saved with the launch it
    /// belongs to. See ``PasteConfiguration``.
    var pasteConfiguration: PasteConfiguration = .legacy
    /// Counts the lane's starts, so a paste started before a restart can tell.
    public var terminalGeneration = 0
    /// Sends a pasted image to ``remoteHost`` (a Mac with no registry). Tests replace it.
    var imageUploader: @Sendable (Data, String) async -> RemoteImagePaste.Outcome = { await RemoteImagePaste.upload(png: $0, host: $1) }
    /// Saves a pasted image and copies it to the configured Mac. Tests replace it.
    var samePath = SamePathPaste()
    /// The running terminal process and its start, nil when none runs. Tests replace it.
    var identityProvider: (@MainActor (AgentTerminalView) -> TerminalIdentity?)?
    struct TerminalIdentity: Equatable { var pid: pid_t; var generation: Int }
    /// What a waiting paste was queued against. Used only to cancel it.
    struct PasteGuard: Equatable {
        var identity: TerminalIdentity?
        var configuration: PasteConfiguration
        var foreground: Foreground?
        var bracketed: Bool
        /// Whether everything could be read.
        var complete: Bool { identity != nil && foreground != nil }
    }
    /// The terminal's foreground job: its process group, its leader and the
    /// leader's start time.
    struct Foreground: Equatable { var group: pid_t; var leader: pid_t; var leaderStart: Int64 }
    /// Reads the foreground job. Tests replace it.
    var foregroundProvider: (@MainActor (AgentTerminalView) -> Foreground?)?
    struct QueuedPaste { var guarded: PasteGuard; var work: @MainActor () -> Void }
    var pasteQueue: [QueuedPaste] = []
    var pasteBusy = false
    private var pasteCancel: PasteCancel?
    private var notice: PasteNoticeView?
    private var noticeToken = 0

    private var colorRequests = TerminalColorSchemeRequests()
    private var clipboardRequests = ClipboardRequests()
    private var flagsMonitor: Any?
    private var reportsColorScheme = false
    public private(set) var colorScheme: TerminalColorScheme?
    private var appAppearanceObservation: NSKeyValueObservation?
    private var inputMonitor: Any?
    let scrollback = ScrollbackGovernor()

    open override func dataReceived(slice: ArraySlice<UInt8>) {
        let requests = colorRequests.scan(slice)
        // OSC 52 writes go on the clipboard here: SwiftTerm 1.11's macOS
        // view drops them. Reading the clipboard back is never answered.
        for text in clipboardRequests.scan(slice) { writeClipboard(text) }
        // The caret stays out of sight while output streams and comes back
        // once it settles: an agent redraws many times a second, hiding and
        // moving the cursor each time, which made the caret flicker.
        if caretShown {
            super.hideCursor(source: getTerminal())
            caretShown = false
        }
        scrollback.willFeed(to: getTerminal())
        super.dataReceived(slice: slice)
        for request in requests { handleColorRequest(request) }
        scheduleCaretReveal()
        onOutput?()
        if onBackgroundSessionRefusal != nil { scheduleRefusalCheck() }
        if onCodexLockChange != nil { scheduleLockCheck() }
    }

    /// Read the screen for the lock screen once output has settled.
    private func scheduleLockCheck() {
        lockCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let handler = self.onCodexLockChange else { return }
                let shown = CodexLockScreen.isShowing(onScreen: self.getTerminal())
                guard shown != self.lockShown else { return }
                self.lockShown = shown
                handler(shown)
            }
        }
        lockCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.refusalSettleDelay, execute: check)
    }

    /// Read the screen once it has stopped drawing, since an agent redraws
    /// many times a second and a wrapped message is only whole at rest.
    private func scheduleRefusalCheck() {
        refusalCheck?.cancel()
        let check = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let handler = self.onBackgroundSessionRefusal else { return }
                let id = BackgroundSessionRefusal.sessionID(onScreen: self.getTerminal())
                guard id != self.refusalShown else { return }
                self.refusalShown = id
                if let id { handler(id) }
            }
        }
        refusalCheck = check
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.refusalSettleDelay, execute: check)
    }

    /// Whether the program wants the cursor shown (DECTCEM).
    private var programWantsCursor = true
    private var caretShown = true
    private var caretReveal: DispatchWorkItem?
    static let caretSettleDelay: TimeInterval = 0.15

    private func scheduleCaretReveal() {
        caretReveal?.cancel()
        let reveal = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.revealCaret() }
        }
        caretReveal = reveal
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.caretSettleDelay, execute: reveal)
    }

    private func revealCaret() {
        guard programWantsCursor, !caretShown else { return }
        caretShown = true
        super.showCursor(source: getTerminal())
    }

    open override func showCursor(source: Terminal) {
        programWantsCursor = true
        scheduleCaretReveal()
    }

    open override func hideCursor(source: Terminal) {
        programWantsCursor = false
        caretReveal?.cancel()
        if caretShown {
            caretShown = false
            super.hideCursor(source: source)
        }
    }

    /// The cursor is a steady block, whatever the program asks for. Agent
    /// TUIs request a blinking cursor and repaint often, which made the
    /// caret flicker; Terminal and other terminals draw it solid.
    open override func cursorStyleChanged(source: Terminal, newStyle: CursorStyle) {
        let steady: CursorStyle
        switch newStyle {
        case .blinkBlock: steady = .steadyBlock
        case .blinkBar: steady = .steadyBar
        case .blinkUnderline: steady = .steadyUnderline
        default: steady = newStyle
        }
        super.cursorStyleChanged(source: source, newStyle: steady)
    }

    /// Draw in the app's appearance and follow it from now on.
    public func followAppearance() {
        cursorStyleChanged(source: getTerminal(), newStyle: .steadyBlock)
        getTerminal().ansi256PaletteStrategy = .xterm
        applyColorScheme()
        appAppearanceObservation = NSApp.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in self?.applyColorScheme() }
        }
    }

    open override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColorScheme()
    }

    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { scaleHint = nil }
        hideScroller()
        applyColorScheme()
    }

    /// The width SwiftTerm reserves on the right for its scroller, which it
    /// always draws in the legacy style whatever the system setting is.
    public static var hiddenScrollerWidth: CGFloat {
        NSScroller.scrollerWidth(for: .regular, scrollerStyle: .legacy)
    }

    /// SwiftTerm's own scroller is private and always legacy, so it shows
    /// as an empty track beside the text. Hide it; a host that wants the
    /// reserved strip gone pushes the view's trailing edge out by
    /// ``hiddenScrollerWidth`` and clips.
    public func hideScroller() {
        for case let scroller as NSScroller in subviews where !scroller.isHidden { scroller.isHidden = true }
    }

    open override func layout() {
        super.layout()
        hideScroller()
    }

    public func applyColorScheme() {
        let appearance = window?.effectiveAppearance ?? NSApp.effectiveAppearance
        let scheme: TerminalColorScheme = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .dark : .light
        guard scheme != colorScheme else { return }
        let changed = colorScheme != nil
        colorScheme = scheme
        var background = NSColor.white, foreground = NSColor.black
        appearance.performAsCurrentDrawingAppearance {
            background = NSColor.textBackgroundColor.usingColorSpace(.deviceRGB) ?? background
            foreground = NSColor.textColor.usingColorSpace(.deviceRGB) ?? foreground
        }
        nativeBackgroundColor = background
        nativeForegroundColor = foreground
        // A dark grey block (light grey in dark mode), with the character
        // under it in the background colour, as Ghostty-based terminals draw
        // it, not the accent blue and not full black.
        caretColor = scheme == .dark ? NSColor(white: 0.72, alpha: 1) : NSColor(white: 0.38, alpha: 1)
        caretTextColor = background
        layer?.backgroundColor = background.cgColor
        installColors(scheme.ansiPalette.map {
            SwiftTerm.Color(red: UInt16($0.red) * 257, green: UInt16($0.green) * 257, blue: UInt16($0.blue) * 257)
        })
        if changed, reportsColorScheme { send(txt: scheme.report) }
        needsDisplay = true
    }

    private func handleColorRequest(_ request: TerminalColorSchemeRequests.Request) {
        switch request {
        case .subscribe: reportsColorScheme = true
        case .unsubscribe: reportsColorScheme = false
        case .query: if let colorScheme { send(txt: colorScheme.report) }
        }
    }

    /// Terminal-style editing keys SwiftTerm leaves to the host, the scroll
    /// wheel and trackpad, and plain pointer movement.
    ///
    /// Plain movement is not passed on: a program that asks for every mouse
    /// event (mode 1003) otherwise hears each pixel the pointer crosses, and
    /// agent TUIs redraw hover states as it passes over them. Clicks, drags
    /// and the wheel still reach it, and ⌘ keeps link previews. A ⌘-click
    /// opens the link under the pointer through `onOpenLink`.
    public func installInputHandling() {
        removeInputHandling()
        installSelectionOverride()
        // Local monitors run on the main thread, inside the app's event loop.
        inputMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .scrollWheel, .mouseMoved, .leftMouseDown, .leftMouseUp]) { [weak self] event in
            guard let self else { return event }
            if event.type == .leftMouseDown || event.type == .leftMouseUp {
                let dropCommand = MainActor.assumeIsolated { () -> Bool in
                    guard event.window === self.window else { return false }
                    if event.type == .leftMouseDown {
                        self.selectsOnShift(event)
                        if !self.isHiddenOrHasHiddenAncestor, self.bounds.contains(self.convert(event.locationInWindow, from: nil)) {
                            self.onUserInteraction?()
                        }
                    }
                    return self.handleLinkClick(event)
                }
                return dropCommand ? Self.withoutCommand(event) ?? event : event
            }
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard event.window === self.window else { return false }
                if event.type == .keyDown {
                    guard self.window?.firstResponder === self else { return false }
                    self.onUserInteraction?()
                    return self.handleKeyDown(event)
                }
                guard !self.isHiddenOrHasHiddenAncestor,
                      self.bounds.contains(self.convert(event.locationInWindow, from: nil)) else { return false }
                if event.type == .mouseMoved {
                    return !event.modifierFlags.contains(.command)
                }
                return self.handleScrollWheel(event)
            }
            return handled ? nil : event
        }
    }

    /// While Shift is held, a drag selects text in the terminal itself even
    /// when the program (tmux, an agent's TUI) has taken the mouse, as in
    /// other Mac terminals; ⌘C then copies it.
    func installSelectionOverride() {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { [weak self] event in
            let shift = event.modifierFlags.contains(.shift)
            MainActor.assumeIsolated {
                guard let self, event.window === self.window else { return }
                self.allowMouseReporting = !shift
            }
            return event
        }
    }

    /// Shift as the press finds it, in case its change was missed while
    /// another app was active: held, the drag selects here.
    func selectsOnShift(_ event: NSEvent) {
        allowMouseReporting = !event.modifierFlags.contains(.shift)
    }

    /// Ends the terminal's process and lets go of it safely. SwiftTerm's
    /// `LocalProcess` watches the child with a dispatch source whose handler
    /// runs on the main queue and, on exit, touches that source again. A pane
    /// closed or replaced while the child exits can release the process and its
    /// source with that handler still queued, which traps ("Resurrection of an
    /// object"). So the source is cancelled first, and the process is kept
    /// alive for two more turns of the main queue, after any handler that was
    /// already queued. Safe to call more than once, and on a process that has
    /// already ended: that one is not signalled again, so a recycled pid is
    /// never hit.
    public func shutDown() {
        processDelegate = nil
        onChildExit = nil
        attachWatcher?.stop()
        attachWatcher = nil
        signalWatchedChild()
        guard let process else { return }
        if process.running { process.terminate() }
        Self.keepAlive(process, turns: 2)
        if let held = heldChildMonitor { heldChildMonitor = nil; Self.keepAlive(held, turns: 2) }
    }

    /// SwiftTerm's `LocalProcess` stops its child-exit source from two queues
    /// at once: the read queue does it when the terminal reaches end of file,
    /// and the main queue does it from the source's own exit handler. Both
    /// read and clear the same property without a lock, and a child that exits
    /// right after closing its terminal makes them overlap, so one retains the
    /// source while the other releases it: "Resurrection of an object", signal
    /// 5. A reference held here keeps the source alive through that overlap.
    /// The property is internal to SwiftTerm, so it is found by name; if a
    /// SwiftTerm release renames it nothing is held and behaviour is as before.
    nonisolated(unsafe) private var heldChildMonitor: DispatchSourceProcess?

    /// The child-exit source of a SwiftTerm process, or nil if it has none.
    nonisolated static func childMonitor(of process: LocalProcess) -> DispatchSourceProcess? {
        Mirror(reflecting: process).children.first { $0.label == "childMonitor" }?.value as? DispatchSourceProcess
    }

    /// Called once, on the main queue, when the terminal's child has exited
    /// and been reaped, whichever way it ended.
    var onChildExit: (() -> Void)?
    private var childWatch: DispatchSourceProcess?
    private var watchedPid: pid_t = 0

    /// Starts the child and watches it until it exits. SwiftTerm stops
    /// watching its child once the terminal reads end of file, which happens
    /// when the child closes the terminal before it exits. A child that then
    /// exits, by a signal or otherwise, would stay a zombie nobody reaps, and
    /// the pane would never learn it ended. This watch is the app's own: it
    /// reaps the child when it exits and calls ``onChildExit``.
    public func startWatchedProcess(executable: String, args: [String] = [], environment: [String]? = nil,
                                    execName: String? = nil, currentDirectory: String? = nil,
                                    watchesClaudeAttach: Bool = false) {
        attachWatcher?.stop()
        attachWatcher = nil
        startProcess(executable: executable, args: args, environment: environment, execName: execName,
                     currentDirectory: currentDirectory)
        if let process { heldChildMonitor = Self.childMonitor(of: process) }
        watchChild()
        // Kernel events on the terminal's process, which becomes `claude attach` through `exec`: nothing runs while it idles.
        if watchesClaudeAttach, let process, process.shellPid > 0, process.running {
            attachWatcher = ClaudeAttachWatcher(pid: process.shellPid)
        }
    }

    /// Ends the sessions screen `claude attach` relaunches, for a pane started with `watchesClaudeAttach`.
    private var attachWatcher: ClaudeAttachWatcher?

    private func watchChild() {
        childWatch?.cancel()
        childWatch = nil
        guard let process, process.shellPid > 0 else { return }
        let pid = process.shellPid
        watchedPid = pid
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.reapWatchedChild() } }
        childWatch = source
        source.activate()
        // A child that exited before the watch began gets no exit event.
        reapWatchedChild()
    }

    /// Reaps the watched child if it has exited. Until it is reaped its pid
    /// cannot be reused, so the pid always names this child.
    private func reapWatchedChild() {
        let pid = watchedPid
        guard pid > 0 else { return }
        var status: Int32 = 0
        let result = waitpid(pid, &status, WNOHANG)
        // 0: still running. ECHILD: SwiftTerm reaped it first.
        guard result == pid || (result == -1 && errno == ECHILD) else { return }
        watchedPid = 0
        childWatch?.cancel()
        childWatch = nil
        attachWatcher?.stop()
        attachWatcher = nil
        let done = onChildExit
        onChildExit = nil
        done?()
    }

    /// Ends a watched child that is still running, even after SwiftTerm has
    /// stopped counting it as running. It stays watched and is reaped when it
    /// exits.
    private func signalWatchedChild() {
        let pid = watchedPid
        guard pid > 0, waitpid(pid, nil, WNOHANG) == 0 else { reapWatchedChild(); return }
        kill(pid, SIGHUP)
        kill(pid, SIGTERM)
    }

    /// Whether the watched child has exited and been reaped, or none was watched.
    var childReaped: Bool { watchedPid == 0 }

    private static func keepAlive(_ object: AnyObject, turns: Int) {
        DispatchQueue.main.async {
            if turns > 1 { keepAlive(object, turns: turns - 1) } else { withExtendedLifetime(object) {} }
        }
    }

    deinit {
        childWatch?.cancel()
        if watchedPid > 0, waitpid(watchedPid, nil, WNOHANG) == 0 { kill(watchedPid, SIGHUP); kill(watchedPid, SIGTERM) }
        if let process {
            if process.running { process.terminate() }
            // The process can outlive this view with exit events still queued, so it is released after them.
            nonisolated(unsafe) let kept: [AnyObject] = [process] + (heldChildMonitor.map { [$0] } ?? [])
            DispatchQueue.main.async { DispatchQueue.main.async { withExtendedLifetime(kept) {} } }
        }
    }

    public func removeInputHandling() {
        if let flagsMonitor { NSEvent.removeMonitor(flagsMonitor) }
        flagsMonitor = nil
        if let inputMonitor { NSEvent.removeMonitor(inputMonitor) }
        inputMonitor = nil
    }

    /// Keys the terminal answers before the menu bar or any SwiftUI view
    /// sees them, while it has focus.
    /// Whether a key press makes the terminal send Ctrl+V: Control with the V
    /// key, with or without Shift. With Option the terminal (option as Meta, its
    /// default, which this app does not change) sends ESC then `v`, never 0x16,
    /// so that combination is not matched. Command makes it a menu shortcut.
    static func isCtrlV(flags: NSEvent.ModifierFlags, characters: String?) -> Bool {
        flags.contains(.control) && flags.isSubset(of: [.control, .shift]) && characters?.lowercased() == "v"
    }

    func handleKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        // ⌘C and ⌘V act here rather than waiting for Edit › Copy and Paste
        // to reach the terminal through the menus, which an app's own menus
        // or views can intercept. Without a selection ⌘C goes on as before.
        if flags == .command {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "c" where hasSelection:
                copy(self)
                return true
            case "v":
                paste(self)
                return true
            default: break
            }
        }
        if flags.isEmpty, event.keyCode == 53, pasteBusy, pasteCancel != nil {
            cancelPaste(announce: true)
            return true
        }
        // Ctrl+V is the agent's own image paste, which on another Mac would
        // read that Mac's clipboard. A paste with nothing to send goes on.
        if Self.isCtrlV(flags: flags, characters: event.charactersIgnoringModifiers), pasteImageIfNeeded(keystroke: true) {
            return true
        }
        // Reopen As keys win over the app's own uses of them while the
        // terminal has focus.
        if let shortcut = shortcutResolver?(event), case .reopen = shortcut, onShortcut?(shortcut) == true {
            return true
        }
        if flags == .command, event.keyCode == 51 {
            send([0x15]) // ⌘⌫ deletes to the start of the line, as in Terminal.
            return true
        }
        if flags == .shift, event.keyCode == 36 || event.keyCode == 76 {
            send([0x0a]) // ⇧↩ is a newline in Claude Code's and Codex's prompts.
            return true
        }
        if flags == .shift {
            // ⇧ with Page Up, Page Down, Home and End browses the scrollback.
            switch event.keyCode {
            case 116: pageUp(); return true
            case 121: pageDown(); return true
            case 115: scroll(toPosition: 0); return true
            case 119: scroll(toPosition: 1); return true
            default: break
            }
        }
        return false
    }

    /// How far the terminal scrolls for a given trackpad travel or wheel
    /// turn; 1 is a line per row height of travel and a step per notch.
    public var scrollSensitivity: CGFloat {
        get { scrollAccumulator.sensitivity }
        set { scrollAccumulator.sensitivity = max(0.1, newValue) }
    }
    private var scrollAccumulator = ScrollStepAccumulator()
    /// Lines the local history moves for each wheel notch, as in Terminal.
    static let wheelLinesPerNotch = 3

    /// The wheel and trackpad, here rather than in SwiftTerm, which turns
    /// each event into one to a screenful of lines and so flies past on a
    /// trackpad. Travel is gathered into steps by `scrollAccumulator`.
    ///
    /// A full-screen program (an agent's TUI, tmux) has no scrollback of its
    /// own here, so the steps go to it: a mouse wheel report each when it
    /// reports the mouse, else an arrow key each. Otherwise, and always with
    /// ⇧, they move the local history.
    private func handleScrollWheel(_ event: NSEvent) -> Bool {
        let terminal = getTerminal()
        let shift = event.modifierFlags.contains(.shift)
        var delta = event.scrollingDeltaY
        // The system turns a ⇧-scrolled mouse wheel sideways.
        if delta == 0, shift, !event.hasPreciseScrollingDeltas { delta = event.scrollingDeltaX }
        let input = ScrollStepAccumulator.Input(event, delta: delta)
        let rowHeight = bounds.height / CGFloat(max(terminal.rows, 1))
        let steps = scrollAccumulator.steps(for: input, rowHeight: rowHeight)
        guard steps != 0 else { return true }
        let count = abs(steps)
        guard terminal.isCurrentBufferAlternate, !shift else {
            let lines = input.isPrecise ? count : count * Self.wheelLinesPerNotch
            if steps > 0 { scrollUp(lines: lines) } else { scrollDown(lines: lines) }
            return true
        }
        if allowMouseReporting, terminal.mouseMode != .off {
            let point = convert(event.locationInWindow, from: nil)
            let column = min(terminal.cols - 1, max(0, Int(point.x / max(bounds.width, 1) * CGFloat(terminal.cols))))
            let row = min(terminal.rows - 1, max(0, Int((bounds.height - point.y) / max(bounds.height, 1) * CGFloat(terminal.rows))))
            for _ in 0..<count {
                terminal.sendEvent(buttonFlags: steps > 0 ? 64 : 65,
                                   x: column, y: row, pixelX: Int(point.x), pixelY: Int(bounds.height - point.y))
            }
        } else {
            let sequence = steps > 0 ? "\u{1b}[A" : "\u{1b}[B"
            for _ in 0..<count { send(txt: sequence) }
        }
        return true
    }

    // MARK: Links

    /// Whether the last left press landed in this view, so its release,
    /// wherever it happens, belongs to it.
    private var pressedHere = false
    private var linkClickCell: (column: Int, row: Int)?

    /// A ⌘-click opens the link under it here rather than in SwiftTerm,
    /// which does not see plain URLs. Every release of a press in this view
    /// goes on without ⌘, wherever it ends, so SwiftTerm does not open the
    /// link again; a program that takes the mouse still hears it. Any open
    /// SwiftTerm still asks for goes through `openLink(_:)` as well.
    /// Returns whether the event should go on without ⌘.
    private func handleLinkClick(_ event: NSEvent) -> Bool {
        if event.type == .leftMouseDown {
            pressedHere = !isHiddenOrHasHiddenAncestor && bounds.contains(convert(event.locationInWindow, from: nil))
            linkClickCell = pressedHere && event.modifierFlags.contains(.command) && event.clickCount == 1 ? cell(at: event) : nil
            return false
        }
        guard pressedHere else { return false }
        pressedHere = false
        let down = linkClickCell
        linkClickCell = nil
        guard event.modifierFlags.contains(.command) else { return false }
        if let down, let up = cell(at: event), down == up, let url = link(atColumn: up.column, row: up.row) {
            openLink(url)
        }
        return true
    }

    /// Give `url` to the app, and open it in the default app when the app
    /// leaves it and it is http, https or mailto.
    public func openLink(_ url: URL) {
        if onOpenLink?(url) == true { return }
        if TerminalLinks.opensInSystem(url) { openInSystem(url) }
    }

    /// Opens a link the app left, after the scheme check: a pull request,
    /// pipeline or commit link goes to AgentsMate.app when it is installed.
    /// Tests replace it.
    var openInSystem: (URL) -> Void = { AgentsMateRouting.open($0) }

    /// Stands in as SwiftTerm's terminal delegate so its own link opener
    /// (an OSC 8 link on a ⌘-release) comes through `openLink(_:)` rather
    /// than straight to NSWorkspace. Everything else goes to the view.
    private lazy var linkDelegate = TerminalLinkDelegate(view: self)

    /// Route SwiftTerm's link requests through `openLink(_:)`. Called from
    /// the initialisers; safe to call again.
    func routeSwiftTermLinks() {
        terminalDelegate = linkDelegate
        scrollback.adopt(getTerminal())
    }

    /// The most history lines this terminal keeps. The memory behind them is
    /// taken as output arrives rather than at once; see ``ScrollbackGovernor``.
    public func setScrollbackLimit(_ lines: Int) {
        scrollback.setLimit(lines, on: getTerminal())
    }

    /// Change the text size or face, first making room for the lines a larger
    /// size rewraps into.
    ///
    /// The size drawn can differ from the one asked for by up to 4%, so that a
    /// cell is a whole number of device pixels wide at the scale of the
    /// display; see ``CellWidthSnap``. It is worked out from `requested` every
    /// time, never from the font already set, and `requested` is what the
    /// caller keeps and saves. Setting a font resets some terminal state, so a
    /// font that is already the one in use is not set again.
    ///
    /// The scale is only read here. A terminal that moves to a display of
    /// another scale keeps its size until the next call, such as a text size
    /// change, or until a new terminal is made for the lane; the box
    /// characters can drift again in between. Before a view has a window the
    /// scale is a guess, see ``fontScale``.
    public func setLaneFont(_ requested: NSFont) {
        let newFont = CellWidthSnap.snapped(requested, scale: fontScale)
        guard !newFont.isEqual(font) else { return }
        scrollback.willChangeFont(from: font, to: newFont, terminal: getTerminal())
        font = newFont
        scrollback.didResize(getTerminal())
    }

    /// The scale of the display the terminal is on: its window's, else the
    /// one it replaces, else the key or main window's, else the main
    /// screen's, else 1. A value that is not a usable scale is passed over.
    /// Before the view is in a window this is a guess: the terminal may start
    /// on a display of another scale, and then keeps this size until the text
    /// size changes or the terminal is made again.
    var fontScale: CGFloat {
        for scale in [window?.backingScaleFactor, scaleHint, Self.fallbackScale()] {
            if let scale, CellWidthSnap.scaleRange.contains(scale) { return scale }
        }
        return 1
    }

    /// The scale of the view this one replaces, for use until it has a window.
    var scaleHint: CGFloat?
    static var fallbackScale: @MainActor () -> CGFloat = {
        let app: NSApplication? = NSApp
        return app?.keyWindow?.backingScaleFactor ?? app?.mainWindow?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor ?? 1
    }

    /// Whether a frame of `newSize` gives the columns and rows the terminal
    /// already has, with room to spare either side, so that the resize is a
    /// no-op for SwiftTerm and nothing needs cutting for it. SwiftTerm finds
    /// the columns as (width minus its scroller) over the width of a cell; the
    /// optimal frame gives that cell width back for the current columns, and
    /// the scroller's width is unknown but between 0 and 40, so both ends are tried.
    func gridIsUnchanged(for newSize: NSSize) -> Bool {
        let terminal = getTerminal()
        let cols = terminal.cols, rows = terminal.rows
        let optimal = getOptimalFrameSize()
        guard cols > 0, rows > 0, optimal.width > 40, optimal.height > 0, newSize.width > 40, newSize.height > 0 else { return false }
        for scroller in [CGFloat(0), 40] {
            let columns = Double(cols) * Double(newSize.width - scroller) / Double(optimal.width - scroller)
            guard columns >= Double(cols) + 0.05, columns < Double(cols + 1) - 0.05 else { return false }
        }
        let height = Double(rows) * Double(newSize.height) / Double(optimal.height)
        return height >= Double(rows) + 0.05 && height < Double(rows + 1) - 0.05
    }

    open override func setFrameSize(_ newSize: NSSize) {
        guard scrollback.isEnabled, !gridIsUnchanged(for: newSize) else {
            super.setFrameSize(newSize)
            return
        }
        scrollback.willResize(from: frame.size, to: newSize, terminal: getTerminal())
        super.setFrameSize(newSize)
        scrollback.didResize(getTerminal())
    }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        routeSwiftTermLinks()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        routeSwiftTermLinks()
    }

    /// The link at a visible cell: the cell's OSC 8 hyperlink, else a plain
    /// http or https URL printed across it.
    public func link(atColumn column: Int, row: Int) -> URL? {
        let terminal = getTerminal()
        guard let line = terminal.getLine(row: row), column >= 0, column < min(terminal.cols, line.count) else { return nil }
        if let payload = line[column].getPayload() as? String {
            return TerminalLinks.hyperlinkURL(fromPayload: payload)
        }
        // Join the visible rows of the soft-wrapped line around the click,
        // so a URL that runs past the right edge is found whole from either
        // row. A hard line break is never joined.
        var first = row, last = row
        while first > 0, isWrapped(line: terminal.getLine(row: first)) { first -= 1 }
        while let next = terminal.getLine(row: last + 1), isWrapped(line: next) { last += 1 }
        let rows = (first...last).map { index -> [Character] in
            guard let line = terminal.getLine(row: index) else { return [] }
            return (0..<min(terminal.cols, line.count)).map { terminal.getCharacter(for: line[$0]) }
        }
        return TerminalLinks.detectedURL(inWrappedRows: rows, row: row - first, column: column)
    }

    /// Whether `line` continues the row above it because the text before it
    /// ran past the right edge. SwiftTerm 1.11 keeps that flag internal on
    /// `BufferLine`, so it is read by reflection; without it a row counts as
    /// its own line, as before.
    private func isWrapped(line: BufferLine?) -> Bool {
        guard let line else { return false }
        return Mirror(reflecting: line).children.first { $0.label == "isWrapped" }?.value as? Bool ?? false
    }

    /// The visible cell under the pointer, measured the way SwiftTerm sizes
    /// its cells.
    private func cell(at event: NSEvent) -> (column: Int, row: Int)? {
        let terminal = getTerminal()
        let point = convert(event.locationInWindow, from: nil)
        let glyph = font.glyph(withName: "W")
        let width = max(1, font.advancement(forGlyph: glyph).width)
        let height = max(1, ceil(CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)))
        let column = Int(point.x / width), row = Int((frame.height - point.y) / height)
        guard point.x >= 0, column < terminal.cols, row >= 0, row < terminal.rows else { return nil }
        return (column, row)
    }

    private nonisolated static func withoutCommand(_ event: NSEvent) -> NSEvent? {
        NSEvent.mouseEvent(with: event.type, location: event.locationInWindow,
                           modifierFlags: event.modifierFlags.subtracting(.command), timestamp: event.timestamp,
                           windowNumber: event.windowNumber, context: nil, eventNumber: event.eventNumber,
                           clickCount: event.clickCount, pressure: event.pressure)
    }

    open override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if window?.firstResponder === self, let shortcut = shortcutResolver?(event) ?? TerminalShortcut(event),
           onShortcut?(shortcut) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Whether some of the terminal's text is selected.
    public var hasSelection: Bool { getSelection()?.isEmpty == false }

    /// Edit › Copy: the selected text, onto ``pasteboard``.
    open override func copy(_ sender: Any) {
        guard let text = getSelection(), !text.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Edit › Paste and ⌘V: what ``pasteboard`` holds, typed in the way
    /// Terminal does it. See ``PasteContent`` for the order. An image or a file
    /// may need a copy made, so those wait for it; pastes after one wait their
    /// turn and arrive in order.
    open override func paste(_ sender: Any) {
        onUserInteraction?()
        let content = PasteContent(pasteboard)
        switch content {
        case .imageFile(let path):
            // An image file is its own typed path, as it always was, except for
            // a lane configured for another registry Mac, where the same-path
            // copy is the point of this change.
            if copiesFiles(pasteConfiguration) {
                _ = pasteImageIfNeeded(keystroke: false, content: content)
            } else {
                pasteFiles([path])
            }
        case .image, .promisedImage:
            _ = pasteImageIfNeeded(keystroke: false, content: content)
        case .files(let paths):
            pasteFiles(paths)
        default:
            let waiting = pasteBusy || !pasteQueue.isEmpty
            if waiting, case .text(let text) = content, !getTerminal().bracketedPasteMode, text.contains(where: \.isNewline) {
                // Without bracketed paste a newline would be Return: not after a wait.
                showNotice("Paste again once the image has been sent.")
                return
            }
            // The content is kept, and turned into bytes only when it is sent.
            enqueuePaste { [weak self] in
                if let self, let bytes = self.pasteBytes(for: content) { self.emit(bytes) }
            }
        }
    }

    /// Stops a paste in progress and drops the ones waiting. Called when the
    /// terminal restarts or closes, and by Esc while an image is being sent.
    public func cancelPaste(announce: Bool = false) {
        pasteCancel?.cancel()
        pasteCancel = nil
        pasteQueue.removeAll()
        if announce { showNotice("Paste cancelled.") }
    }

    /// Whether the paste is an image, which this takes over. Copies the image
    /// now, so a later change to the clipboard does not matter. Then, by what
    /// the lane was configured to do (see ``PasteConfiguration``):
    ///
    /// - no registry: as it always was, uploaded to ``remoteHost`` or Ctrl+V;
    /// - a Mac that is this lane's configured place: Ctrl+V on a hub, which
    ///   reads this Mac's clipboard; on a client, or for any other registry
    ///   Mac, a private file saved here, copied to the same path there, and
    ///   its path typed once every copy is in place;
    /// - anything uncertain: a message and nothing sent. Ctrl+V is never
    ///   sent in place of a failed or refused copy.
    ///
    /// The path, unlike a clipboard, goes to wherever the program runs.
    func pasteImageIfNeeded(keystroke: Bool, content given: PasteContent? = nil) -> Bool {
        let config = pasteConfiguration
        if keystroke {
            // A real Ctrl+V is never held back for anything but an actual
            // image on the clipboard, and this check does no file work: with
            // text, files or nothing on it the key reaches the program as it
            // always did, whatever the program is.
            guard PasteContent.isPlainImage(pasteboard) else { return false }
            // The program reads the clipboard of the Mac it runs on, so for a
            // lane set for another registry Mac the image goes there as a path,
            // and for no known place nothing is sent. With no registry: as before.
            switch (config.mode, config.target) {
            case (.legacy, _): if remoteHost == nil { return false }
            case (_, .registryMac), (_, .uncertain): break
            default: return false
            }
        }
        let content = given ?? (keystroke ? .image : PasteContent(pasteboard))
        guard content.isImage else { return false }
        if config.mode == .legacy, case .imageFile = content { return false }
        let raw: Task<Result<Data, RemoteImagePaste.Failure>, Never>?
        var filePath: String?
        switch content {
        case .image:
            let copied = RemoteImagePaste.copyImageData(from: pasteboard)
            raw = Task { copied }
        case .imageFile(let path):
            filePath = path
            raw = Self.readFileNow(path)
        default:
            raw = nil
        }
        let promised = content == .promisedImage
        enqueuePaste { [weak self] in
            if promised {
                self?.showNotice("That image can't be read yet. Save it as a file and copy the file.")
            } else {
                self?.runImagePaste(raw: raw, filePath: filePath, config: config)
            }
        }
        return true
    }

    /// Typed paths of copied files. For a lane on another registry Mac an
    /// image file goes across as an image and any other file is refused,
    /// since its path would mean nothing there; no file is ever uploaded.
    func pasteFiles(_ paths: [String]) {
        let config = pasteConfiguration
        // The file a same-path copy will send is chosen, and read, when the
        // paste is made, off the main thread; a file replaced while the paste
        // waits is not the one that goes. A typed path reads nothing.
        let copied: Task<Result<Data, RemoteImagePaste.Failure>, Never>? =
            copiesFiles(config) && paths.count == 1 && PasteContent.isImageFile(URL(fileURLWithPath: paths[0])) ? Self.readFileNow(paths[0]) : nil
        enqueuePaste { [weak self] in
            guard let self else { return }
            if let copied {
                self.runImagePaste(raw: copied, filePath: paths[0], config: config)
            } else {
                // The local path, as it always was.
                self.emit(Array(self.pasteInputText(paths.map(ShellQuote.quote).joined(separator: " ") + " ",
                                                   bracketed: self.getTerminal().bracketedPasteMode).utf8))
            }
        }
    }

    /// Starts reading an image file now: its identity, then its bytes from the
    /// open file, both off the main thread.
    static func readFileNow(_ path: String) -> Task<Result<Data, RemoteImagePaste.Failure>, Never> {
        Task.detached(priority: .userInitiated) {
            RemoteImagePaste.readImageFile(path, expected: RemoteImagePaste.FileIdentity.of(path))
        }
    }

    /// Whether an image file on this lane is sent as a same-path copy: only
    /// for a lane configured for another registry Mac, on a Mac with a registry.
    func copiesFiles(_ config: PasteConfiguration) -> Bool {
        guard config.mode == .client || config.mode == .hub, case .registryMac = config.target else { return false }
        return true
    }

    /// Runs `work` now when nothing is ahead of it, exactly as ever. When it
    /// has to wait, what it was queued against is saved, and it runs only if
    /// all of it still holds, so a program that took over, a restart or a
    /// changed target cancels it. A check can only cancel; it never chooses
    /// where anything goes. A small gap after the last check remains.
    func enqueuePaste(_ work: @escaping @MainActor () -> Void) {
        if pasteBusy || !pasteQueue.isEmpty {
            guard pasteQueue.count < 8 else {
                showNotice("Too many pastes are waiting, so this one was dropped.")
                return
            }
            pasteQueue.append(QueuedPaste(guarded: currentGuard(), work: work))
        } else {
            work()
        }
    }

    func currentGuard() -> PasteGuard {
        PasteGuard(identity: currentIdentity(), configuration: pasteConfiguration, foreground: currentForeground(),
                   bracketed: getTerminal().bracketedPasteMode)
    }

    func currentForeground() -> Foreground? {
        if let foregroundProvider { return foregroundProvider(self) }
        guard let process, process.childfd >= 0 else { return nil }
        let group = tcgetpgrp(process.childfd)
        guard group > 0 else { return nil }
        // A job whose leader has exited (`a | b` with `a` gone) is still the same job.
        return Foreground(group: group, leader: group, leaderStart: ProcessStart.of(group) ?? 0)
    }

    func finishPaste() {
        pasteBusy = false
        pasteCancel = nil
        while !pasteBusy, !pasteQueue.isEmpty {
            let item = pasteQueue.removeFirst()
            guard item.guarded.complete, item.guarded == currentGuard() else {
                showNotice("The session changed while this paste waited, so it was not sent.")
                continue
            }
            item.work()
        }
    }

    func currentIdentity() -> TerminalIdentity? {
        if let identityProvider { return identityProvider(self) }
        guard let process, process.running, process.shellPid > 0 else { return nil }
        return TerminalIdentity(pid: process.shellPid, generation: terminalGeneration)
    }

    /// Bytes for the program. Tests collect them instead.
    var sink: (([UInt8]) -> Void)?
    func emit(_ bytes: [UInt8]) { if let sink { sink(bytes) } else { send(bytes) } }

    private func typePath(_ path: String) {
        emit(Array(pasteInputText(ShellQuote.quote(path) + " ", bracketed: getTerminal().bracketedPasteMode).utf8))
    }

    private func runImagePaste(raw: Task<Result<Data, RemoteImagePaste.Failure>, Never>?, filePath: String?, config: PasteConfiguration) {
        switch (config.mode, config.target) {
        case (.legacy, _):
            runLegacyImagePaste(raw: raw, filePath: filePath)
        case (.broken, .thisMac), (.hub, .thisMac):
            if let filePath { typePath(filePath) } else { emit([0x16]) }
        case (_, .uncertain), (.broken, _):
            showNotice("Can't tell where this session runs, so the image was not pasted.")
        case (.client, .thisMac):
            runSamePath(raw: raw, alias: nil, config: config)
        case (_, .registryMac(let alias)):
            runSamePath(raw: raw, alias: alias, config: config)
        }
    }

    /// A Mac with no registry: as before. Uploads to the lane's own ssh host
    /// and falls back to Ctrl+V; a local lane sends Ctrl+V or the file's path.
    private func runLegacyImagePaste(raw: Task<Result<Data, RemoteImagePaste.Failure>, Never>?, filePath: String?) {
        guard let host = remoteHost, AgentSessionStop.isValidHost(host), let raw else {
            if let filePath { typePath(filePath) } else { emit([0x16]) }
            return
        }
        pasteBusy = true
        let upload = imageUploader
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishPaste() }
            var png: Data?
            if case .success(let data) = await raw.value, case .success(let converted) = await Task.detached(operation: { RemoteImagePaste.pngData(data) }).value {
                png = converted
            }
            if let png, case .uploaded(let path) = await upload(png, host) {
                self.typePath(path)
            } else {
                RemoteImagePaste.log("image paste to a remote lane fell back to a plain paste")
                self.emit([0x16])
            }
        }
    }

    /// The task's result, or `.failure(.unreadable)` if it has not finished in
    /// `seconds` (a file on a stalled mount), so a paste cannot hold the queue forever.
    static func waiting(for task: Task<Result<Data, RemoteImagePaste.Failure>, Never>, seconds: TimeInterval) async -> Result<Data, RemoteImagePaste.Failure> {
        await withCheckedContinuation { continuation in
            let once = NSLock()
            nonisolated(unsafe) var done = false
            func finish(_ value: Result<Data, RemoteImagePaste.Failure>) {
                once.lock(); defer { once.unlock() }
                guard !done else { return }
                done = true
                continuation.resume(returning: value)
            }
            Task { finish(await task.value) }
            DispatchQueue.global().asyncAfter(deadline: .now() + seconds) { finish(.failure(.unreadable)) }
        }
    }

    private func runSamePath(raw: Task<Result<Data, RemoteImagePaste.Failure>, Never>?, alias: String?, config: PasteConfiguration) {
        guard let raw, let started = currentIdentity() else {
            showNotice("The session is not running, so nothing was pasted.")
            return
        }
        pasteBusy = true
        let cancel = PasteCancel()
        pasteCancel = cancel
        let copier = samePath
        let startGuard = currentGuard()
        let still: @MainActor () -> Bool = { [weak self] in
            guard let self else { return false }
            // The terminal, its start, its foreground job and its input mode, and the target.
            return !cancel.isCancelled && self.currentIdentity() == started && self.pasteConfiguration == config
                && startGuard.complete && self.currentGuard() == startGuard
        }
        Task { @MainActor [weak self] in
            guard let self else { cancel.cancel(); return }
            defer { self.hideWorkingNotice(); self.finishPaste() }
            self.showNotice(alias.map { "Sending image to \($0)… (Esc cancels)" } ?? "Saving image… (Esc cancels)", sticky: true)
            let prepared: Result<Data, RemoteImagePaste.Failure>
            switch await Self.waiting(for: raw, seconds: 20) {
            case .failure(let failure): prepared = .failure(failure)
            case .success(let data): prepared = await Task.detached(priority: .userInitiated) { RemoteImagePaste.pngData(data) }.value
            }
            guard case .success(let png) = prepared else {
                if case .failure(let failure) = prepared { self.showNotice(RemoteImagePaste.message(for: failure)) }
                return
            }
            // The terminal, its start and its target, once more before anything is written.
            guard still() else {
                self.showNotice(cancel.isCancelled ? "Paste cancelled." : "The session changed, so the image was not pasted.")
                return
            }
            let result: Result<String, SamePathPaste.Failure> = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do { continuation.resume(returning: .success(try copier.run(png: png, alias: alias, cancel: cancel))) }
                    catch let failure as SamePathPaste.Failure { continuation.resume(returning: .failure(failure)) }
                    catch { continuation.resume(returning: .failure(.writeFailed)) }
                }
            }
            switch result {
            case .failure(let failure):
                RemoteImagePaste.log("image paste copy failed: \(failure)")
                self.showNotice(failure.message)
            case .success(let path):
                // And again before the path is typed; if anything moved, the copies go.
                guard still() else {
                    await Task.detached { copier.discard(path: path, alias: alias) }.value
                    self.showNotice(cancel.isCancelled ? "Paste cancelled." : "The session changed, so the image was not pasted.")
                    return
                }
                self.typePath(path)
            }
        }
    }

    /// The bytes ⌘V sends for what ``pasteboard`` holds now, or nil when
    /// there is nothing to send. An image is Ctrl+V, the bytes for a program
    /// that reads this Mac's clipboard.
    func pasteInput() -> [UInt8]? { pasteBytes(for: PasteContent(pasteboard)) }

    func pasteBytes(for content: PasteContent) -> [UInt8]? {
        let bracketed = getTerminal().bracketedPasteMode
        switch content {
        case .files(let paths):
            return Array(pasteInputText(paths.map(ShellQuote.quote).joined(separator: " ") + " ", bracketed: bracketed).utf8)
        case .imageFile(let path):
            return Array(pasteInputText(ShellQuote.quote(path) + " ", bracketed: bracketed).utf8)
        case .text(let text):
            // A shell without bracketed paste takes a paste line by line, as in Terminal.
            return Array((bracketed ? pasteInputText(text, bracketed: true) : text).utf8)
        case .image:
            return [0x16]
        case .promisedImage, .none:
            return nil
        }
    }

    // MARK: Notice

    /// A short note in the terminal's own area. It never takes focus or
    /// clicks, is read out by VoiceOver, and goes away by itself unless it
    /// reports work in progress.
    func showNotice(_ text: String, sticky: Bool = false) {
        noticeToken += 1
        let token = noticeToken
        let view = notice ?? PasteNoticeView()
        if notice == nil {
            notice = view
            view.frame = NSRect(x: 8, y: 8, width: max(80, bounds.width - 16), height: 26)
            view.autoresizingMask = [.width, .maxYMargin]
            addSubview(view)
        }
        view.show(text, working: sticky)
        if !sticky {
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self, self.noticeToken == token else { return }
                self.notice?.removeFromSuperview()
                self.notice = nil
            }
        }
    }

    /// Drops the "sending" note; a failure note that replaced it stays its six seconds.
    func hideWorkingNotice() {
        guard notice?.isWorking == true else { return }
        noticeToken += 1
        notice?.removeFromSuperview()
        notice = nil
    }

    /// The notice now showing, for tests.
    var noticeText: String? { notice?.text }

    /// A clipboard write a program asked for (OSC 52), onto ``pasteboard``.
    func writeClipboard(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Clear the screen and scrollback, then ask the program to redraw.
    public func clearScreen() {
        scrollback.willFeed(to: getTerminal())
        feed(text: "\u{1b}[2J\u{1b}[3J\u{1b}[H")
        send([0x0c])
    }

    // MARK: Drop

    /// Text dropped on the terminal is typed in; files arrive as quoted
    /// paths, the way Terminal does it.
    public static let droppedTypes: [NSPasteboard.PasteboardType] = [.fileURL, .URL, .string]

    open override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingPasteboard.availableType(from: Self.droppedTypes) == nil ? [] : .copy
    }

    open override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    open override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let pasteboard = sender.draggingPasteboard
        let text: String
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            // Files go the way ⌘V sends them: another Mac gets an image file
            // as an image and a note for anything else.
            pasteFiles(urls.map(\.path))
            window?.makeFirstResponder(self)
            return true
        } else if let string = pasteboard.string(forType: .string), !string.isEmpty {
            text = string
        } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [URL], !urls.isEmpty {
            text = urls.map(\.absoluteString).joined(separator: " ")
        } else {
            return false
        }
        pasteText(text)
        window?.makeFirstResponder(self)
        return true
    }

    /// Type `text` in as a paste, never followed by Return. Control
    /// characters are stripped so the text cannot end the paste early or
    /// drive the terminal.
    /// Whether the program takes a paste as one block.
    public var acceptsBracketedPaste: Bool { getTerminal().bracketedPasteMode }

    public func pasteText(_ text: String) {
        send(txt: pasteInputText(text, bracketed: getTerminal().bracketedPasteMode))
    }

    private func pasteInputText(_ text: String, bracketed: Bool) -> String {
        let cleaned = pasteSanitizer(text)
        return bracketed ? "\u{1b}[200~" + cleaned + "\u{1b}[201~" : cleaned.replacingOccurrences(of: "\n", with: " ")
    }
}

/// SwiftTerm's terminal delegate for an `AgentTerminalView`: the view's own
/// handling for everything but link requests, which go to `openLink(_:)`.
/// Bells and other unhandled requests keep SwiftTerm's defaults, as they
/// did with the view as its own delegate.
final class TerminalLinkDelegate: TerminalViewDelegate {
    private unowned let view: AgentTerminalView

    init(view: AgentTerminalView) { self.view = view }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        view.sizeChanged(source: source, newCols: newCols, newRows: newRows)
    }
    func setTerminalTitle(source: TerminalView, title: String) { view.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        view.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }
    func send(source: TerminalView, data: ArraySlice<UInt8>) { view.send(source: source, data: data) }
    func scrolled(source: TerminalView, position: Double) { view.scrolled(source: source, position: position) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { view.rangeChanged(source: source, startY: startY, endY: endY) }
    /// OSC 52 writes are taken from the output in `dataReceived(slice:)`,
    /// so one coming here as well would be written twice.
    func clipboardCopy(source: TerminalView, content: Data) {}

    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) {
        guard let url = TerminalLinks.url(from: link) else { return }
        view.openLink(url)
    }
}

/// Quoting for the one shell line a lane starts with.
public enum ShellQuote {
    public static func quote(_ s: String) -> String {
        // Scalar by scalar: an apostrophe joined to a combining mark is one
        // Character, which a search for "'" steps over.
        var quoted = String.UnicodeScalarView()
        quoted.append("'")
        for scalar in s.unicodeScalars {
            if scalar == "'" { quoted.append(contentsOf: "'\\''".unicodeScalars) } else { quoted.append(scalar) }
        }
        quoted.append("'")
        return String(quoted)
    }

    /// Text with every control character but newline and tab removed.
    public static func pasteSafe(_ text: String) -> String {
        String(String.UnicodeScalarView(text.unicodeScalars.filter {
            $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0)
        }))
    }
}

/// The short note at the bottom of a terminal: sending an image, or why
/// nothing was pasted. Never first responder and never hit by the pointer, so
/// it cannot take focus from the terminal; its text is announced to VoiceOver.
final class PasteNoticeView: NSVisualEffectView {
    private let label = NSTextField(labelWithString: "")
    private(set) var isWorking = false
    var text: String { label.stringValue }

    override init(frame: NSRect) {
        super.init(frame: frame)
        material = .popover
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        layer?.cornerRadius = 6
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.textColor = .labelColor
        label.lineBreakMode = .byTruncatingTail
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setAccessibilityElement(false)
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ message: String, working: Bool) {
        isWorking = working
        label.stringValue = message
        setAccessibilityLabel(message)
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
}
