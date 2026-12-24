#if os(macOS)
import AppKit
import SwiftTerm
import AgentsMateStatus

/// What an ``AgentProcessTerminalView`` tells its owner.
public protocol AgentProcessTerminalViewDelegate: AnyObject {
    func sizeChanged(source: AgentProcessTerminalView, newCols: Int, newRows: Int)
    func setTerminalTitle(source: AgentProcessTerminalView, title: String)
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?)
    func processTerminated(source: TerminalView, exitCode: Int32?)
}

/// SwiftTerm's terminal view wired to an ``AgentProcess`` instead of its
/// `LocalProcess`, which has a race on child exit (see ``AgentProcess``).
open class AgentProcessTerminalView: TerminalView, @preconcurrency TerminalViewDelegate, @preconcurrency AgentProcessDelegate {
    public private(set) var process: AgentProcess!

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        terminalDelegate = self
        process = AgentProcess(delegate: self)
        sizeOwnership = .shared
        sizeOwnership.register(self)
    }

    /// Decides whether this terminal may size its session: see ``SizeOwnership``.
    public var sizeOwnership: SizeOwnership! {
        didSet { sizeOwnership.register(self) }
    }
    /// The size the program's terminal was last given, so the same size is never sent twice.
    private var sentSize: (cols: UInt16, rows: UInt16)?
    /// Whether a size change was held back because this Mac was not in use.
    private var sizeIsHeld = false
    /// How many sizes and redraw requests this terminal has sent its program, for tests and diagnostics.
    public private(set) var sizesSent = 0

    public weak var processDelegate: AgentProcessTerminalViewDelegate?

    /// The least time between two sizes sent to the program while the view is being resized.
    static let resizeInterval: TimeInterval = 0.1
    private var lastResizeSent: TimeInterval = -.infinity
    private var resizeIsPending = false

    /// A single resize reaches the program at once. While a divider or window
    /// edge is dragged the grid changes at every column crossed, and a program
    /// such as tmux redraws everything each time, so sizes go out at most once
    /// per ``resizeInterval``. The last one is always sent, read from the view
    /// when it goes, so the program cannot be left at a size passed on the way.
    /// On a Mac nobody is using the size is held back until the person returns.
    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard process.running else { return }
        processDelegate?.sizeChanged(source: self, newCols: newCols, newRows: newRows)
        guard sizeOwnership.isActiveDevice else {
            sizeIsHeld = true
            return
        }
        guard !resizeIsPending else { return }
        let wait = lastResizeSent + Self.resizeInterval - ProcessInfo.processInfo.systemUptime
        guard wait > 0 else { return sendSize() }
        resizeIsPending = true
        // The main queue runs during a live resize or drag too.
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            guard let self else { return }
            self.resizeIsPending = false
            self.sendSize()
        }
    }

    private func sendSize(force: Bool = false) {
        guard process.running else { return }
        sizeIsHeld = false
        var size = getWindowSize()
        if let sent = sentSize, sent.cols == size.ws_col, sent.rows == size.ws_row {
            // The terminal has this size already, so setting it again would tell the program nothing:
            // when the session has to take it back, the program is asked to read it again instead.
            if force { if programSizesOnSignal { askProgramToReadSize() } else { nudgeSize() } }
            return
        }
        lastResizeSent = ProcessInfo.processInfo.systemUptime
        sentSize = (size.ws_col, size.ws_row)
        sizesSent += 1
        onSizeSent?(Int(size.ws_col))
        _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
    }

    /// SIGWINCH to the terminal's foreground programs: tmux, `claude attach` and ssh each send their size on it.
    private func askProgramToReadSize() {
        let group = tcgetpgrp(process.childfd)
        if group > 0 { killpg(group, SIGWINCH) } else if process.shellPid > 0 { kill(process.shellPid, SIGWINCH) }
        sizesSent += 1
    }

    /// Whether the program sends its size on every SIGWINCH, changed or not. tmux does. `claude attach` does not: it
    /// drops the signal when its terminal has the size it had, so its session stayed at the other Mac's size.
    private var programSizesOnSignal = false
    /// How long the program has to see the first of the two sizes ``nudgeSize()`` sends, over ssh too.
    /// On a busy Mac the program can read its size only after the second one is set, and then sees no change, so a
    /// session still drawn at another width gets the two sizes again with longer between them, and no more after the last.
    static let nudgeGaps: [TimeInterval] = [0.15, 0.6, 1.5]
    /// How long the session has to redraw before it is looked at again.
    static let nudgeCheck: TimeInterval = 1
    /// Each width given to the program's terminal, for tests.
    var onSizeSent: ((Int) -> Void)?
    private var nudging = false

    /// Give the terminal one column less and then its real size, which a program that ignores an unchanged size
    /// passes on, so the session is drawn at this terminal's size again.
    private func nudgeSize(attempt: Int = 0) {
        var size = getWindowSize()
        guard !nudging, size.ws_col > 2 else { return }
        nudging = true
        size.ws_col -= 1
        sentSize = (size.ws_col, size.ws_row)
        lastResizeSent = ProcessInfo.processInfo.systemUptime
        sizesSent += 1
        onSizeSent?(Int(size.ws_col))
        _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.nudgeGaps[attempt]) { [weak self] in
            guard let self else { return }
            self.nudging = false
            self.sendSize()
            guard attempt + 1 < Self.nudgeGaps.count else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.nudgeCheck) { [weak self] in
                guard let self, self.process.running, self.window != nil, self.drawnAtAnotherWidth,
                      self.sizeOwnership.secondsSinceInput() < SizeOwnership.recentUse else { return }
                self.nudgeSize(attempt: attempt + 1)
            }
        }
    }

    // MARK: A size another terminal set

    /// How long after a whole redraw the screen is looked at, so the redraw is complete.
    static let lostSizeSettle: TimeInterval = 0.4
    private var lostSizeCheckIsPending = false
    /// When this terminal last took its size back from another one.
    private var lastTakenBack: TimeInterval = -.infinity

    /// Another terminal that attaches the session sizes it, whether or not anyone is using its Mac, and the session
    /// then redraws here at that size. Look once the redraw is done.
    private func lookForLostSize() {
        guard !programSizesOnSignal, !lostSizeCheckIsPending, process.running, window != nil else { return }
        lostSizeCheckIsPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.lostSizeSettle) { [weak self] in
            guard let self else { return }
            self.lostSizeCheckIsPending = false
            self.takeBackLostSize()
        }
    }

    /// Take the size back when the session is drawn at another terminal's width and this Mac is the one in use. Only
    /// once for each time the person touches this Mac, so two Macs used in turn settle on the one touched last.
    private func takeBackLostSize() {
        guard process.running, window != nil, !nudging, drawnAtAnotherWidth else { return }
        let now = sizeOwnership.now(), idle = sizeOwnership.secondsSinceInput()
        guard idle < SizeOwnership.recentUse, now - idle > lastTakenBack else { return }
        lastTakenBack = now
        nudgeSize()
    }

    /// Whether the rules drawn from the left edge, which Claude draws across the whole width, all stop short of the
    /// right edge, or run on into the next row.
    var drawnAtAnotherWidth: Bool {
        let cols = terminal.cols
        var widest = 0
        var rowIsAllRule = false
        for row in 0..<terminal.rows {
            guard let line = terminal.getLine(row: row) else { rowIsAllRule = false; continue }
            let count = min(cols, line.count)
            func isRule(_ x: Int) -> Bool { terminal.getCharacter(for: line[x]) == "\u{2500}" }
            guard count > 20, isRule(0) else { rowIsAllRule = false; continue }
            if rowIsAllRule { return true }
            guard (0..<10).allSatisfy(isRule) else { rowIsAllRule = false; continue }
            guard let end = (0..<count).last(where: { ![" ", "\0"].contains(terminal.getCharacter(for: line[$0])) }), isRule(end)
            else { rowIsAllRule = false; continue }
            widest = max(widest, end + 1)
            rowIsAllRule = end + 1 == cols && (0..<count).allSatisfy(isRule)
        }
        return widest > 0 && widest < cols - 1
    }

    /// A pane brought on screen may show a session another terminal sized while it was away.
    open override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, process != nil { lookForLostSize() }
    }

    /// This Mac is in use again: send a size held back meanwhile, and with `force`, make the session take this
    /// terminal's size even if it is the one sent last. Only a terminal in a window does.
    func takeSize(force: Bool) {
        guard process.running, window != nil, sizeOwnership.isActiveDevice, force || sizeIsHeld else { return }
        sendSize(force: force)
    }

    public func clipboardCopy(source: TerminalView, content: Data) {
        if let text = String(bytes: content, encoding: .utf8) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([text as NSString])
        }
    }

    public func setTerminalTitle(source: TerminalView, title: String) {
        processDelegate?.setTerminalTitle(source: self, title: title)
    }

    public func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {
        processDelegate?.hostCurrentDirectoryUpdate(source: source, directory: directory)
    }

    open func send(source: TerminalView, data: ArraySlice<UInt8>) {
        process.send(data: data)
    }

    open func scrolled(source: TerminalView, position: Double) {}

    open func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}

    public func startProcess(executable: String = "/bin/bash", args: [String] = [], environment: [String]? = nil,
                             execName: String? = nil, currentDirectory: String? = nil) {
        // A helper's pipe open right now must not be inherited by a terminal that runs for hours.
        InheritedDescriptors.closeOnExec()
        let size = getWindowSize()
        sentSize = (size.ws_col, size.ws_row)
        sizeIsHeld = false
        programSizesOnSignal = ([executable] + args).contains { $0.contains("tmux") }
        process.startProcess(executable: executable, args: args, environment: environment,
                             execName: execName, currentDirectory: currentDirectory)
    }

    public func terminate() {
        process.terminate()
    }

    open func processTerminated(_ source: AgentProcess, exitCode: Int32?) {
        processDelegate?.processTerminated(source: self, exitCode: exitCode)
    }

    open func dataReceived(slice: ArraySlice<UInt8>) {
        feed(byteArray: slice)
        if Self.clearsScreen(slice) { lookForLostSize() }
    }

    /// Whether the output erases the screen (`ESC [ 2 J`), as a program does before it draws everything again.
    static func clearsScreen(_ slice: ArraySlice<UInt8>) -> Bool {
        slice.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return false }
            let erase: [UInt8] = [0x1b, 0x5b, 0x32, 0x4a]
            return memmem(base, bytes.count, erase, erase.count) != nil
        }
    }

    open func getWindowSize() -> winsize {
        let f = frame
        return winsize(ws_row: UInt16(terminal.rows), ws_col: UInt16(terminal.cols),
                       ws_xpixel: UInt16(f.width), ws_ypixel: UInt16(f.height))
    }
}
#endif
