import Foundation

/// Keeping this process's open files out of the terminals it starts.
///
/// A terminal's child is started with `forkpty` or `posix_spawn`, and either one passes it every descriptor that is not
/// marked close-on-exec. The pipes `Pipe()` makes are not marked. So a pipe a helper was reading at that moment (a host
/// listing, a tmux listing, `claude agents`) had its write end copied into `claude attach`, `ssh -t` or `tmux attach`,
/// which run for hours: the reader never saw end of file, the sweep or listing it belonged to never finished, and no host
/// was asked again, so rows stopped attaching. Marking every descriptor close-on-exec just before a terminal starts
/// keeps them in this process only; the terminal's own standard input, output and error are set up by the spawn itself.
public enum InheritedDescriptors {
    /// Mark every open descriptor above standard error close-on-exec.
    public static func closeOnExec() {
        let limit = min(Int32(getdtablesize()), 65_536)
        guard limit > 3 else { return }
        for fd in 3..<limit {
            let flags = fcntl(fd, F_GETFD)
            if flags >= 0, flags & FD_CLOEXEC == 0 { _ = fcntl(fd, F_SETFD, flags | FD_CLOEXEC) }
        }
    }
}
