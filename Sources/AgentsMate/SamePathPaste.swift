import Foundation
import CryptoKit
import AgentsMateStatus

/// Stops a paste in progress. Ends only the one ssh it started.
final class PasteCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var process: Process?

    var isCancelled: Bool { lock.withLock { cancelled } }

    func cancel() {
        let running: Process? = lock.withLock { cancelled = true; return process }
        if let running, running.isRunning { BoundedProcessOutput.end(running) }
    }

    func track(_ process: Process?) -> Bool {
        lock.withLock {
            self.process = process
            return !cancelled
        }
    }
}

/// A screenshot pasted as a path that is the same on every Mac that needs it.
///
/// The image is written once to a private folder on this Mac. When the lane
/// is configured to run on another registry Mac, the same bytes are written
/// to the very same absolute path there. The path is typed only after every
/// copy is in place and has been read back. Nothing is read from any
/// clipboard but this Mac's, and the path goes wherever the program runs.
struct SamePathPaste: Sendable {
    enum Failure: Error, Equatable {
        case folderUnsafe
        case writeFailed
        case remoteHome
        case homesDiffer
        case remoteFailed
        case verifyFailed
        case cancelled

        var message: String {
            switch self {
            case .folderUnsafe: "The paste folder on this Mac is not safe to use."
            case .writeFailed: "The image could not be saved on this Mac."
            case .remoteHome: "The other Mac's home folder could not be read."
            case .homesDiffer: "The other Mac's home folder differs from this one, so the image was not sent."
            case .remoteFailed: "The image could not be saved on the other Mac."
            case .verifyFailed: "The saved image did not check out, so it was not pasted."
            case .cancelled: "Paste cancelled."
            }
        }
    }

    static let folderName = "Library/Caches/agentsmate-paste"
    static let keepSeconds: TimeInterval = 24 * 60 * 60
    static let connectTimeout = 5
    static let sshTimeout: TimeInterval = 30
    static let replyLimit = 4096

    var home: URL = FileManager.default.homeDirectoryForCurrentUser
    var ssh = "/usr/bin/ssh"
    /// Removed from this Mac's real paths before they are compared with or
    /// sent to the other Mac. Empty in the app; tests use it to stand two
    /// "Macs" with one home path side by side in one file system.
    var pathPrefix = ""
    /// Called with the local path after every copy is written, before the
    /// final check. Tests use it to swap the file.
    var afterCopies: (@Sendable (String) -> Void)?

    private static let pendingLock = NSLock()
    nonisolated(unsafe) private static var pending: Set<String> = []

    static func uuidFileName(_ name: String) -> Bool {
        guard name.hasSuffix(".png"), name == name.lowercased() else { return false }
        return UUID(uuidString: String(name.dropLast(4))) != nil
    }

    // MARK: Entry

    /// Writes `png` here and, for `alias`, on that Mac at the same path.
    /// Returns the absolute path. Blocks: call off the main thread.
    func run(png: Data, alias: String?, cancel: PasteCancel) throws -> String {
        let id = UUID().uuidString.lowercased()
        let name = id + ".png"
        let folder = try localFolder()
        Self.pendingLock.withLock { _ = Self.pending.insert(name) }
        defer { Self.pendingLock.withLock { _ = Self.pending.remove(name) } }
        Self.cleanLocal(folder: folder)
        let realPath = folder.appendingPathComponent(name).path
        let path = virtual(realPath)
        var madeLocal = false, madeRemote = false
        do {
            guard !cancel.isCancelled else { throw Failure.cancelled }
            try writeLocal(png, folder: folder, name: name, id: id)
            madeLocal = true
            if let alias {
                try checkRemoteHome(alias: alias, folder: folder, cancel: cancel)
                madeRemote = true
                try writeRemote(png, alias: alias, name: name, id: id, expectedPath: path, cancel: cancel)
                try verifyRemote(alias: alias, name: name, png: png, cancel: cancel)
            }
            afterCopies?(realPath)
            try verifyLocal(folder: folder, name: name, png: png)
            if let alias { try verifyRemote(alias: alias, name: name, png: png, cancel: cancel) }
            guard !cancel.isCancelled else { throw Failure.cancelled }
            return path
        } catch {
            if madeLocal { unlink(realPath) }
            if madeRemote, let alias { removeRemote(alias: alias, name: name, cancel: PasteCancel()) }
            throw cancel.isCancelled ? Failure.cancelled : error
        }
    }

    /// Removes what a paste made, here and on `alias`, when it is not going to be used.
    func discard(path: String, alias: String?) {
        let name = (path as NSString).lastPathComponent
        guard Self.uuidFileName(name) else { return }
        unlink(pathPrefix + path)
        if let alias { removeRemote(alias: alias, name: name, cancel: PasteCancel()) }
    }

    func virtual(_ path: String) -> String {
        !pathPrefix.isEmpty && path.hasPrefix(pathPrefix) ? String(path.dropFirst(pathPrefix.count)) : path
    }

    // MARK: This Mac

    func localFolder() throws -> URL {
        let uid = getuid()
        var url = home
        func safe(_ path: String, mode: mode_t? = nil) -> Bool {
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == uid else { return false }
            if let mode { return info.st_mode & 0o7777 == mode }
            return info.st_mode & 0o022 == 0
        }
        guard safe(home.path) else { throw Failure.folderUnsafe }
        for part in ["Library", "Caches"] {
            url.appendPathComponent(part)
            guard safe(url.path) else { throw Failure.folderUnsafe }
        }
        url.appendPathComponent("agentsmate-paste")
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT, mkdir(url.path, 0o700) == 0 else { throw Failure.folderUnsafe }
        }
        guard safe(url.path, mode: 0o700) else { throw Failure.folderUnsafe }
        return url
    }

    private func writeLocal(_ png: Data, folder: URL, name: String, id: String) throws {
        let temp = folder.appendingPathComponent("." + id + ".tmp").path
        let final = folder.appendingPathComponent(name).path
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.writeFailed }
        var ok = fchmod(fd, 0o600) == 0
        ok = ok && png.withUnsafeBytes { raw -> Bool in
            var offset = 0
            while offset < raw.count {
                let n = write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n <= 0 { return false }
                offset += n
            }
            return true
        }
        ok = ok && fsync(fd) == 0
        close(fd)
        guard ok, (try? readBack(temp, expected: png)) == true else { unlink(temp); throw Failure.writeFailed }
        guard renamex_np(temp, final, UInt32(RENAME_EXCL)) == 0 else { unlink(temp); throw Failure.writeFailed }
    }

    /// Opens without following a link and checks owner, type, mode, size and hash.
    func readBack(_ path: String, expected: Data) throws -> Bool {
        let fd = open(path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_mode & 0o7777 == 0o600, info.st_nlink == 1, Int(info.st_size) == expected.count else { return false }
        var data = Data(capacity: expected.count)
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n < 0 { return false }
            if n == 0 { break }
            data.append(buffer, count: n)
            if data.count > expected.count { return false }
        }
        return SHA256.hash(data: data) == SHA256.hash(data: expected)
    }

    private func verifyLocal(folder: URL, name: String, png: Data) throws {
        guard (try? readBack(folder.appendingPathComponent(name).path, expected: png)) == true else { throw Failure.verifyFailed }
    }

    /// Removes this Mac's own old pasted images: regular files named by a
    /// UUID, owned by this user, a day old, and not needed by a paste in progress.
    static func cleanLocal(folder: URL, now: Date = Date(), holding extra: Set<String> = []) {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        let held = pendingLock.withLock { pending }.union(extra)
        for name in names {
            let isTemp = name.hasPrefix(".") && name.hasSuffix(".tmp") && UUID(uuidString: String(name.dropFirst().dropLast(4))) != nil
            guard (uuidFileName(name) || isTemp), !held.contains(name) else { continue }
            let path = folder.appendingPathComponent(name).path
            var info = stat()
            guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
                  now.timeIntervalSince(Date(timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec))) > keepSeconds else { continue }
            unlink(path)
        }
    }

    // MARK: The other Mac

    /// `ssh -o BatchMode=yes -o ConnectTimeout=5 -T -- alias script`.
    func sshArguments(alias: String, script: String) -> [String]? {
        guard AgentHosts.isValidName(alias), !alias.contains("@") else { return nil }
        return ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(Self.connectTimeout)", "-T", "--", alias, script]
    }

    private func runSSH(alias: String, script: String, input: Data?, cancel: PasteCancel) -> (status: Int32, output: String)? {
        guard let arguments = sshArguments(alias: alias, script: script), !cancel.isCancelled else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ssh)
        process.arguments = arguments
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        guard (try? process.run()) != nil else { return nil }
        guard cancel.track(process) else { BoundedProcessOutput.end(process); return nil }
        defer { _ = cancel.track(nil) }
        let writer = stdin.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            if let input { try? writer.write(contentsOf: input) }
            try? writer.close()
        }
        guard let data = BoundedProcessOutput.read(process, from: stdout, limit: Self.replyLimit, timeout: Self.sshTimeout) else { return nil }
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private func checkRemoteHome(alias: String, folder: URL, cancel: PasteCancel) throws {
        guard let reply = runSSH(alias: alias, script: "printf '%s' \"$HOME\"", input: nil, cancel: cancel), reply.status == 0 else {
            throw cancel.isCancelled ? Failure.cancelled : Failure.remoteHome
        }
        let remoteHome = reply.output
        guard remoteHome.hasPrefix("/"), !remoteHome.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
            throw Failure.remoteHome
        }
        guard remoteHome + "/" + Self.folderName == virtual(folder.path) else { throw Failure.homesDiffer }
    }

    /// The script that makes the private folder, clears old pasted images of
    /// this user, and writes standard input to a temporary file that is
    /// checked by size and hash and then linked into place without replacing
    /// anything. Every substituted value is a validated UUID, a number or hex.
    static func writeScript(id: String, size: Int, hash: String) -> String {
        let d = "\"$HOME/\(folderName)\""
        return [
            "umask 077",
            "me=$(id -u) || exit 70",
            "for p in \"$HOME\" \"$HOME/Library\" \"$HOME/Library/Caches\"; do [ -d \"$p\" ] && [ ! -L \"$p\" ] && [ \"$(stat -f %u \"$p\")\" = \"$me\" ] || exit 71; m=$(stat -f %Lp \"$p\"); case \"$m\" in *[2367]?|*?[2367]) exit 71;; esac; done",
            "d=\(d)",
            "[ -e \"$d\" ] || mkdir -m 700 \"$d\" || exit 72",
            "[ -d \"$d\" ] && [ ! -L \"$d\" ] && [ \"$(stat -f %u \"$d\")\" = \"$me\" ] && [ \"$(stat -f %Lp \"$d\")\" = 700 ] || exit 72",
            "find \"$d\" -maxdepth 1 -type f -name '????????-????-????-????-????????????.png' -user \"$me\" -mtime +0 -delete 2>/dev/null",
            "find \"$d\" -maxdepth 1 -type f -name '.????????-????-????-????-????????????.tmp' -user \"$me\" -mtime +0 -delete 2>/dev/null",
            "t=\"$d/.\(id).tmp\"",
            "n=\"$d/\(id).png\"",
            "( set -C; cat > \"$t\" ) || exit 73",
            "[ -f \"$t\" ] && [ ! -L \"$t\" ] && [ \"$(stat -f %z \"$t\")\" = \(size) ] && [ \"$(shasum -a 256 < \"$t\" | cut -d' ' -f1)\" = \(hash) ] || { rm -f \"$t\"; exit 74; }",
            "ln \"$t\" \"$n\" || { rm -f \"$t\"; exit 75; }",
            "rm -f \"$t\"",
            "printf '%s\\n' \"$n\"",
        ].joined(separator: "; ")
    }

    static func verifyScript(id: String) -> String {
        "f=\"$HOME/\(folderName)/\(id).png\"; [ -f \"$f\" ] && [ ! -L \"$f\" ] && [ \"$(stat -f %u \"$f\")\" = \"$(id -u)\" ] && [ \"$(stat -f %Lp \"$f\")\" = 600 ] || exit 76; stat -f %z \"$f\"; shasum -a 256 < \"$f\" | cut -d' ' -f1"
    }

    private func writeRemote(_ png: Data, alias: String, name: String, id: String, expectedPath: String, cancel: PasteCancel) throws {
        let hash = Self.hex(png)
        let script = Self.writeScript(id: id, size: png.count, hash: hash)
        guard let reply = runSSH(alias: alias, script: script, input: png, cancel: cancel) else {
            throw cancel.isCancelled ? Failure.cancelled : Failure.remoteFailed
        }
        guard reply.status == 0 else { throw Failure.remoteFailed }
        guard reply.output.trimmingCharacters(in: .newlines) == expectedPath else { throw Failure.homesDiffer }
    }

    private func verifyRemote(alias: String, name: String, png: Data, cancel: PasteCancel) throws {
        let id = String(name.dropLast(4))
        guard let reply = runSSH(alias: alias, script: Self.verifyScript(id: id), input: nil, cancel: cancel), reply.status == 0 else {
            throw cancel.isCancelled ? Failure.cancelled : Failure.verifyFailed
        }
        let lines = reply.output.split(separator: "\n").map(String.init)
        guard lines.count == 2, lines[0] == String(png.count), lines[1] == Self.hex(png) else { throw Failure.verifyFailed }
    }

    private func removeRemote(alias: String, name: String, cancel: PasteCancel) {
        guard Self.uuidFileName(name) else { return }
        let id = String(name.dropLast(4))
        _ = runSSH(alias: alias, script: "d=\"$HOME/\(Self.folderName)\"; rm -f \"$d/\(id).png\" \"$d/.\(id).tmp\"", input: nil, cancel: cancel)
    }

    static func hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The start time of a process, to tell a pid from the one that took its place.
enum ProcessStart {
    static func of(_ pid: pid_t) -> Int64? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride, info.kp_proc.p_pid == pid else { return nil }
        return Int64(info.kp_proc.p_starttime.tv_sec) * 1_000_000 + Int64(info.kp_proc.p_starttime.tv_usec)
    }
}
