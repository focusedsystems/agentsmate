import Foundation

/// How a terminal's process ended.
public enum TerminalExit: Equatable, Sendable {
    case exited(Int32)
    case signaled
    case unknown

    init(waitStatus status: Int32) {
        let low = status & 0x7f
        if low == 0 { self = .exited((status >> 8) & 0xff) }
        else if low != 0x7f { self = .signaled }
        else { self = .unknown }
    }

    /// Whether this is how an attach over ssh ends when the network drops: ssh's own failure code, 255, or a signal
    /// the app did not send (a terminal the app ends itself is never reported as ending by itself). A remote command's
    /// own exit, `/exit` or a detach inside the session, comes back as that command's code instead.
    public var looksLikeNetworkDrop: Bool {
        switch self {
        case .exited(let code): code == 255
        case .signaled: true
        case .unknown: false
        }
    }
}
