import Foundation
import AgentsMateStatus
import CryptoKit
#if canImport(Darwin)
import Darwin
#endif

/// The ssh options every automatic connection carries, so nothing in the
/// person's ssh configuration can add forwarding, a shared connection, a
/// command or variables to a connection nobody asked for.
///
/// `ControlMaster=no` and `ControlPath=none` stop it joining a connection
/// that was opened with forwarding, at the cost of a new handshake each time
/// (about 0.3 s against 0.17 s on a shared connection). `ProxyJump` is not
/// removed: an alias may need it to be reached at all, and a jump host
/// forwards nothing of its own. `SendEnv` cannot be cleared from the command
/// line (the first value read wins, and the system file's `LANG` and `LC_*`
/// come after it), so those two locale variables are still sent.
public enum AutomaticSSH {
    public static let options: [String] = [
        "-a", "-x",
        "-o", "ForwardAgent=no", "-o", "ForwardX11=no", "-o", "ForwardX11Trusted=no", "-o", "ClearAllForwardings=yes",
        "-o", "ControlMaster=no", "-o", "ControlPath=none",
        "-o", "PermitLocalCommand=no", "-o", "RemoteCommand=none", "-o", "SendEnv=-*",
        "-o", "StrictHostKeyChecking=yes", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
        "-o", "BatchMode=yes", "-o", "ConnectTimeout=5",
    ]
}

/// Where an app's open set is kept on the hub, one versioned file per app,
/// beside (never inside) the lane list, so `lanes.json` and the restore
/// script are untouched.
public enum OpenLanePaths {
    /// An app id that can go in a path and an ssh command: ASCII letters, digits, dot, underscore and dash, by scalar, not
    /// starting with a dot and with no `..`. Anything else is not an app this feature serves.
    public static func isValidAppID(_ appID: String) -> Bool {
        !appID.isEmpty && appID.utf8.count <= 100 && !appID.hasPrefix(".") && !appID.contains("..") && appID.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39) || ($0.value >= 0x41 && $0.value <= 0x5A) || ($0.value >= 0x61 && $0.value <= 0x7A)
                || $0.value == 0x2E || $0.value == 0x5F || $0.value == 0x2D
        }
    }

    public static func relativePath(appID: String) -> String {
        ".local/state/agentsmate/\(appID)/open-lanes.v1.json"
    }
}

/// Reads and replaces the shared file. Writes are compare-and-swap: they
/// succeed only if the file is still exactly what the caller read, so two
/// Macs writing together never lose a change silently.
public protocol OpenLaneTransport: Sendable {
    /// The file's bytes, nil when there is no file. Throws when it cannot be
    /// reached; never answers nil for that.
    func read() throws -> Data?
    /// Replace the file with `data` if it still holds `expected` (nil: no
    /// file). False when it changed meanwhile.
    func write(_ data: Data, replacing expected: Data?) throws -> Bool
}

public struct OpenLaneStorageError: Error, CustomStringConvertible, Equatable {
    public var message: String
    /// The file is there but over the size limit, which is a file to set aside, not an outage.
    public var isTooLarge = false
    public var description: String { message }
    public init(message: String, isTooLarge: Bool = false) { self.message = message; self.isTooLarge = isTooLarge }
}

/// The hub's own file: a lock file beside it is held while the file is
/// compared and replaced, the replacement is written to a temporary file with
/// mode 0600 in a 0700 folder and renamed over it.
public struct LocalOpenLaneTransport: OpenLaneTransport {
    public var file: URL
    public var lockTimeout: TimeInterval

    public init(file: URL, lockTimeout: TimeInterval = 3) {
        self.file = file
        self.lockTimeout = lockTimeout
    }

    public init(appID: String, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.init(file: home.appendingPathComponent(OpenLanePaths.relativePath(appID: appID)))
    }

    public func read() throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw OpenLaneStorageError(message: "cannot read: errno \(errno)")
        }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { throw OpenLaneStorageError(message: "not a file") }
        guard info.st_size <= OpenLaneBoard.maximumBytes else { throw OpenLaneStorageError(message: "file too large", isTooLarge: true) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        return try handle.read(upToCount: OpenLaneBoard.maximumBytes + 1) ?? Data()
    }

    public func write(_ data: Data, replacing expected: Data?) throws -> Bool {
        let directory = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // The same lock the ssh transport takes on the hub: a directory made with mkdir, broken when a minute old,
        // so a write made here and one made over ssh exclude each other.
        let lock = directory.appendingPathComponent(".open-lanes.lock.d").path
        let deadline = Date().addingTimeInterval(lockTimeout)
        while mkdir(lock, 0o700) != 0 {
            guard errno == EEXIST else { throw OpenLaneStorageError(message: "cannot lock: errno \(errno)") }
            var info = stat()
            if stat(lock, &info) == 0, Date().timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) > 60 { rmdir(lock); continue }
            guard Date() < deadline else { throw OpenLaneStorageError(message: "locked") }
            usleep(20_000)
        }
        defer { rmdir(lock) }
        guard try read() == expected else { return false }
        let temp = directory.appendingPathComponent(file.lastPathComponent + ".tmp.\(getpid())")
        let fd = open(temp.path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw OpenLaneStorageError(message: "cannot write: errno \(errno)") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            unlink(temp.path)
            throw error
        }
        guard rename(temp.path, file.path) == 0 else {
            let code = errno
            unlink(temp.path)
            throw OpenLaneStorageError(message: "cannot replace: errno \(code)")
        }
        return true
    }
}

/// The hub's file from another Mac, over ssh in batch mode. The remote
/// commands are fixed text with only validated words in them; nothing read
/// from the file is ever run.
public struct SSHOpenLaneTransport: OpenLaneTransport {
    public var hub: String
    public var appID: String
    public var ssh: String
    public var timeout: TimeInterval
    /// Stops here the file's bytes it was handed, so a hostile hub cannot fill memory.
    public var limit: Int = OpenLaneBoard.maximumBytes

    public init(hub: String, appID: String, ssh: String = "/usr/bin/ssh", timeout: TimeInterval = 15) {
        self.hub = hub; self.appID = appID; self.ssh = ssh; self.timeout = timeout
    }

    var isUsable: Bool { AttachOnly.isSafeWord(hub) && OpenLanePaths.isValidAppID(appID) }
    var path: String { "~/" + OpenLanePaths.relativePath(appID: appID) }

    /// Prints `F` and a newline before the file, so an empty file is told from no file.
    var readCommand: String { "if [ -f \(path) ]; then printf 'F\\n'; cat \(path); fi" }

    /// Take a lock directory, compare the file's SHA-256 with what the caller
    /// read, replace it from standard input when they match (exit 0), and
    /// leave it alone when they do not (exit 3). A lock older than a minute
    /// is broken.
    func writeCommand(expected: Data?, replacement: Data) -> String {
        let digest = Self.digest(expected)
        let bytes = replacement.count
        let sum = SHA256Hex.digest(replacement)
        let temp = "\(path).tmp.$$"
        return preamble(lock: true)
            + "if [ -f \(path) ]; then have=$(shasum -a 256 < \(path) | cut -d' ' -f1); else have=none; fi; "
            + "if [ \"$have\" != '\(digest)' ]; then exit 3; fi; "
            // Installed only when every byte arrived: a dropped connection leaves a short file that is removed, never renamed.
            + "if cat > \(temp) && [ \"$(wc -c < \(temp) | tr -d ' ')\" = '\(bytes)' ] "
            + "&& [ \"$(shasum -a 256 < \(temp) | cut -d' ' -f1)\" = '\(sum)' ]; then mv \(temp) \(path); else rm -f \(temp); exit 5; fi"
    }

    private func preamble(lock: Bool) -> String {
        let dir = (path as NSString).deletingLastPathComponent
        let lock = "\(dir)/.open-lanes.lock.d"
        return "umask 077; mkdir -p \(dir) && chmod 700 \(dir) || exit 2; "
            + "n=0; until mkdir \(lock) 2>/dev/null; do n=$((n+1)); [ $n -gt 60 ] && exit 4; "
            + "[ -n \"$(find \(lock) -maxdepth 0 -mmin +1 2>/dev/null)\" ] && rmdir \(lock) 2>/dev/null; sleep 0.1; done; "
            + "trap 'rmdir \(lock) 2>/dev/null' EXIT; "
    }

    static func digest(_ data: Data?) -> String {
        guard let data else { return "none" }
        return SHA256Hex.digest(data)
    }

    func arguments(_ remote: String) -> [String] { AutomaticSSH.options + ["--", hub, remote] }

    public func read() throws -> Data? {
        guard isUsable else { throw OpenLaneStorageError(message: "not a usable hub or app id") }
        // The exact text that goes to ssh is checked, not an earlier form of it.
        guard OpenLaneShell.isPrintableASCII(readCommand), OpenLaneShell.isPrintableASCII(hub) else { throw OpenLaneStorageError(message: "not a usable command") }
        let result = try run(arguments(readCommand), input: nil)
        guard result.status == 0 else { throw OpenLaneStorageError(message: "ssh exited \(result.status)") }
        if result.output.isEmpty { return nil }
        guard result.output.starts(with: Data("F\n".utf8)) else { throw OpenLaneStorageError(message: "unexpected answer") }
        return result.output.dropFirst(2)
    }

    public func write(_ data: Data, replacing expected: Data?) throws -> Bool {
        guard isUsable else { throw OpenLaneStorageError(message: "not a usable hub or app id") }
        guard data.count <= OpenLaneBoard.maximumBytes else { throw OpenLaneStorageError(message: "too large") }
        let command = writeCommand(expected: expected, replacement: data)
        guard OpenLaneShell.isPrintableASCII(command), OpenLaneShell.isPrintableASCII(hub) else { throw OpenLaneStorageError(message: "not a usable command") }
        let result = try run(arguments(command), input: data)
        switch result.status {
        case 0: return true
        case 3: return false
        default: throw OpenLaneStorageError(message: "ssh exited \(result.status)")
        }
    }

    private func run(_ arguments: [String], input: Data?) throws -> (status: Int32, output: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ssh)
        process.arguments = arguments
        let out = Pipe(), err = Pipe(), inPipe = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = input == nil ? FileHandle.nullDevice : inPipe
        try process.run()
        if let input {
            DispatchQueue.global(qos: .utility).async {
                try? inPipe.fileHandleForWriting.write(contentsOf: input)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        DispatchQueue.global(qos: .utility).async { _ = BoundedProcessOutput.drain(err.fileHandleForReading, limit: 4096) {} }
        guard let data = BoundedProcessOutput.read(process, from: out, limit: limit + 4, timeout: timeout) else {
            throw OpenLaneStorageError(message: "answer too large", isTooLarge: true)
        }
        return (process.terminationStatus, data)
    }
}

/// SHA-256 as lower-case hex, for the compare-and-swap.
enum SHA256Hex {
    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
