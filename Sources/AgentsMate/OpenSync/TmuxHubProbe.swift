import Foundation
import AgentsMateStatus

/// Runs a command with its output bounded and a time limit, ending that child and no other.
public protocol BoundedCommandRunner: Sendable {
    /// The whole output, or nil when it was longer than `limit`, the command failed, or it ran past `timeout`.
    func run(executable: String, arguments: [String], environment: [String: String]?, limit: Int, timeout: TimeInterval) async -> Data?
}

public struct ProcessCommandRunner: BoundedCommandRunner {
    public init() {}
    public func run(executable: String, arguments: [String], environment: [String: String]?, limit: Int, timeout: TimeInterval) async -> Data? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                // Only an absolute path is run, never a name looked up in whatever PATH this process has.
                guard executable.hasPrefix("/") else { continuation.resume(returning: nil); return }
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                if let environment { process.environment = environment }
                let out = Pipe()
                process.standardOutput = out
                process.standardError = FileHandle.nullDevice
                process.standardInput = FileHandle.nullDevice
                guard (try? process.run()) != nil else { continuation.resume(returning: nil); return }
                let data = BoundedProcessOutput.read(process, from: out, limit: limit, timeout: timeout)
                continuation.resume(returning: process.terminationStatus == 0 ? data : nil)
            }
        }
    }
}

public extension AttachOnly {
    /// One question that returns both halves of what an attach needs from the host that holds the hub's file
    /// and the tmux session: the session's identity (the same fields the identity query returns) and the hub's
    /// board, read in the same reply. Both are made in one shell, here or over ssh with the automatic options.
    /// A reply with either half missing is no answer (see ``parseCombined(_:nonce:name:)``).
    static func combinedQuery(name: String, host: String, appID: String, nonce: String, thisMac: Set<String>, registryNames: Set<String> = [],
                              tmux: String = TmuxBinary.local, remoteTmux: String = TmuxBinary.remote,
                              ssh: String = "/usr/bin/ssh", socket: String? = nil) -> (executable: String, arguments: [String])? {
        guard isSafeWord(name), isSafeWord(host), OpenLanePaths.isValidAppID(appID), nonce.utf8.count == 16, OpenLaneShell.isHex(nonce),
              isSafeProgram(tmux), isSafeProgram(remoteTmux), isSafeProgram(ssh), socket.map(isSafeWord) ?? true else { return nil }
        let isLocal = AttachOnly.isThisMac(host, thisMac, registryNames: registryNames)
        let program = OpenLaneShell.quote(isLocal ? tmux : remoteTmux) + " -u -f /dev/null" + (socket.map { " -L " + OpenLaneShell.quote($0) } ?? "")
        let board = "$HOME/" + OpenLanePaths.relativePath(appID: appID)
        let script = "printf '%s\\n' 'AMX-\(nonce)-1'; \(program) list-sessions -F \(OpenLaneShell.quote(queryFormat)) 2>/dev/null; "
            + "printf '%s\\n' 'AMX-\(nonce)-2'; if [ -f \"\(board)\" ]; then printf 'F\\n'; head -c \(OpenLaneBoard.maximumBytes + 1) \"\(board)\"; fi; "
            + "printf '\\n%s\\n' 'AMX-\(nonce)-3'"
        guard OpenLaneShell.isPrintableASCII(script) else { return nil }
        if isLocal { return ("/bin/sh", ["-c", script]) }
        // The machine's own record must name the alias, as for the attach.
        let guarded = "if [ \"$(cat \"$HOME/.config/agent-hosts/self\" 2>/dev/null)\" = \(OpenLaneShell.quote(host)) ]; then \(script); else exit 1; fi"
        guard OpenLaneShell.isPrintableASCII(guarded) else { return nil }
        return (ssh, AutomaticSSH.options + ["--", host, guarded])
    }

    /// The two halves of a reply to ``combinedQuery(name:host:appID:nonce:thisMac:tmux:remoteTmux:ssh:socket:)``.
    /// Nil unless all three markers are there in order, the board half starts `F` and decodes, and the session
    /// half is either empty (no such session: not running) or has exactly one match (more than one is no answer).
    static func parseCombined(_ output: Data, nonce: String, name: String) -> CombinedAnswer? {
        guard output.count <= OpenLaneBoard.maximumBytes + 64 * 1024, let text = String(data: output, encoding: .utf8) else { return nil }
        let m1 = "AMX-\(nonce)-1\n", m2 = "AMX-\(nonce)-2\n", m3 = "\nAMX-\(nonce)-3\n"
        guard text.hasPrefix(m1), let r2 = text.range(of: m2), let r3 = text.range(of: m3, options: .backwards),
              r2.upperBound <= r3.lowerBound else { return nil }
        let sessions = String(text[text.index(text.startIndex, offsetBy: m1.count)..<r2.lowerBound])
        let tail = String(text[r3.upperBound...])
        guard tail.isEmpty else { return nil }
        var boardText = String(text[r2.upperBound..<r3.lowerBound])
        guard boardText.hasPrefix("F\n") else { return nil }
        boardText.removeFirst(2)
        guard let board = try? OpenLaneBoard.decode(Data(boardText.utf8)), !board.isNewerThanKnown else { return nil }
        let lines = sessions.split(separator: "\n").filter { $0.split(separator: "\t", omittingEmptySubsequences: false).first.map(String.init) == name }
        switch lines.count {
        case 0: return CombinedAnswer(liveness: .absent, board: board)
        case 1:
            guard let identity = identity(named: name, in: String(lines[0])) else { return nil }
            return CombinedAnswer(liveness: .live(identity), board: board)
        default: return nil
        }
    }
}

/// The real probe: asks the host that holds the hub's file and the session, with a bound and a timeout.
public struct TmuxHubProbe: SessionProbe {
    public var appID: String
    public var thisMac: Set<String>
    public var registryNames: Set<String>
    public var hub: String
    public var runner: any BoundedCommandRunner
    public var timeout: TimeInterval
    public var tmux: String
    public var socket: String?
    public var nonce: @Sendable () -> String

    public init(appID: String, hub: String, thisMac: Set<String>, registryNames: Set<String> = [], runner: any BoundedCommandRunner = ProcessCommandRunner(),
                timeout: TimeInterval = 10, tmux: String = TmuxBinary.local, socket: String? = nil,
                nonce: @escaping @Sendable () -> String = { String(format: "%016llx", UInt64.random(in: 0...UInt64.max)) }) {
        self.appID = appID; self.hub = hub; self.thisMac = thisMac; self.registryNames = registryNames; self.runner = runner
        self.timeout = timeout; self.tmux = tmux; self.socket = socket; self.nonce = nonce
    }

    private static let limit = OpenLaneBoard.maximumBytes + 96 * 1024

    public func livenessAndBoard(kind: String, host: String, session: String) async -> CombinedAnswer? {
        // Only when the session's host is the hub: one machine answers both halves.
        guard kind == "tmux", host.lowercased() == hub.lowercased() else { return nil }
        let n = nonce()
        guard let q = AttachOnly.combinedQuery(name: session, host: host, appID: appID, nonce: n, thisMac: thisMac, registryNames: registryNames, tmux: tmux, socket: socket),
              let data = await runner.run(executable: q.executable, arguments: q.arguments, environment: nil, limit: Self.limit, timeout: timeout)
        else { return nil }
        return AttachOnly.parseCombined(data, nonce: n, name: session)
    }

    public func liveness(kind: String, host: String, session: String) async -> SessionLiveness {
        guard kind == "tmux", let q = AttachOnly.identityQuery(name: session, host: host, thisMac: thisMac, registryNames: registryNames, tmux: tmux, socket: socket),
              let data = await runner.run(executable: q.executable, arguments: q.arguments, environment: nil, limit: 64 * 1024, timeout: timeout),
              let text = String(data: data, encoding: .utf8) else { return .unknown }
        let matches = text.split(separator: "\n").filter { $0.split(separator: "\t", omittingEmptySubsequences: false).first.map(String.init) == session }
        switch matches.count {
        case 0: return .absent
        case 1: return AttachOnly.identity(named: session, in: String(matches[0])).map { .live($0) } ?? .unknown
        default: return .unknown
        }
    }
}
