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
    }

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
    public func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard process.running else { return }
        processDelegate?.sizeChanged(source: self, newCols: newCols, newRows: newRows)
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

    private func sendSize() {
        guard process.running else { return }
        lastResizeSent = ProcessInfo.processInfo.systemUptime
        var size = getWindowSize()
        _ = PseudoTerminalHelpers.setWinSize(masterPtyDescriptor: process.childfd, windowSize: &size)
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
    }

    open func getWindowSize() -> winsize {
        let f = frame
        return winsize(ws_row: UInt16(terminal.rows), ws_col: UInt16(terminal.cols),
                       ws_xpixel: UInt16(f.width), ws_ypixel: UInt16(f.height))
    }
}
#endif
