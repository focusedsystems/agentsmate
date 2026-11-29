import Foundation
import AgentsMateStatus

/// The check made right before a rename attaches a background session: that
/// exact session is listed by `claude agents --json` now, with a live
/// process. `claude attach` can start a session that has stopped, so a
/// cached listing is never enough. A read that fails, times out, cannot be
/// parsed, or lists the session without a process says no.
///
/// This cannot tell whether anything else is attached: the list has no
/// field for it.
enum HeadlessRenameLiveCheck {
    /// The process that lists the sessions on `host`, here when nil: the
    /// command in the host's login shell, over ssh in batch mode for another
    /// Mac. Nil for a host name ssh cannot be handed safely.
    static func command(host: String?, config: HostSessionsConfiguration) -> (executable: String, arguments: [String])? {
        let list = ShellQuote.quote(config.claude) + " agents --json 2>/dev/null"
        guard let host else { return (config.shell, ["-lc", list]) }
        guard AgentHosts.isValidName(host) else { return nil }
        let remote = ShellQuote.quote(config.shell) + " -lc " + ShellQuote.quote(list)
        return (config.ssh, ["-o", "BatchMode=yes", "-o", "ConnectTimeout=\(config.connectTimeout)",
                             "-T", "--", host, remote])
    }

    /// The most a listing may be.
    static let maximumAnswer = 1 << 20

    /// Whether `data` (the output of `claude agents --json`) lists exactly
    /// `agentID` with a live process.
    static func lists(_ data: Data, agentID: String) -> Bool {
        guard HostSessions.isValidAgentID(agentID),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return false }
        return entries.contains { entry in
            guard entry["id"] as? String == agentID else { return false }
            return entry["pid"] is Int || entry["status"] is String
        }
    }

    /// Ask now. Runs off the main thread and gives up after the config's
    /// timeout (ten seconds at most).
    static func isLive(agentID: String, host: String?, config: HostSessionsConfiguration) async -> Bool {
        guard let command = command(host: host, config: config) else { return false }
        let timeout = min(config.timeout, 10)
        return await Task.detached(priority: .utility) { () -> Bool in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: command.executable)
            process.arguments = command.arguments
            let stdout = Pipe()
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            guard let data = BoundedProcessOutput.read(process, from: stdout, limit: maximumAnswer, timeout: timeout),
                  process.terminationReason == .exit, process.terminationStatus == 0 else { return false }
            return lists(data, agentID: agentID)
        }.value
    }
}
