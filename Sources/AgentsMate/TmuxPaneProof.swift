import Foundation
import AgentsMateStatus

/// Proof that the program in front of a lane's terminal is the agent, when the
/// terminal's own process is a tmux client.
///
/// A lane that attaches a tmux session runs `exec tmux attach-session`, so the
/// terminal's foreground process is the tmux client itself and never the agent,
/// and the plain foreground check can never pass. What stands in for it is what
/// tmux says about exactly this client: its process id is the terminal's, it is
/// attached to exactly the row's session, and the program in the front pane of
/// that session is the agent, with the pane in no mode and taking input.
///
/// The question is `list-clients`, which only reads a server that already runs
/// and never starts one. Anything unclear is not a proof.
enum TmuxPaneProof {
    struct Reading: Equatable, Sendable {
        var clientPID: Int32
        var session: String
        var program: String
        var inMode: Bool
        var dead: Bool
        var inputOff: Bool
        var readOnly: Bool
        var control: Bool
    }

    enum Verdict: Equatable, Sendable {
        /// This terminal's own client shows the agent in its front pane, ready for input.
        case confirmed
        /// The front pane runs something other than the agent, or nothing.
        case notAgent
        /// The front pane is in copy mode or another mode that takes the keys.
        case paneBusyWithMode
        /// tmux could not say, or said something that is not exactly this client and session.
        case unconfirmed
    }

    /// The fields asked for, one client per line, tab-separated.
    static let format = ["#{client_pid}", "#{client_session}", "#{pane_current_command}", "#{pane_in_mode}", "#{pane_dead}",
                         "#{pane_input_off}", "#{client_readonly}", "#{client_control_mode}"].joined(separator: "\t")

    /// `-u` so a locale-less app still gets tabs; `-f /dev/null` so that even a
    /// server started by mistake would read no configuration. `list-clients` never
    /// starts one.
    static let arguments = ["-f", "/dev/null", "-u", "list-clients", "-F", format]

    /// A session name tmux reads as itself in a target: nothing that tmux treats
    /// as a separator or an id, and nothing a field split could break on.
    static func isUnambiguousSessionName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.hasPrefix("=")
            && !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || ":.$".unicodeScalars.contains($0) }
    }

    static func parse(_ output: String) -> [Reading]? {
        var readings: [Reading] = []
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 8, let pid = Int32(fields[0]), pid > 0 else { return nil }
            readings.append(Reading(clientPID: pid, session: fields[1], program: fields[2], inMode: fields[3] != "0",
                                    dead: fields[4] != "0", inputOff: fields[5] != "0", readOnly: fields[6] != "0",
                                    control: fields[7] != "0"))
        }
        return readings
    }

    /// What tmux's answer proves about the client with process id `clientPID`, which must be
    /// the only one with it, attached to exactly `session`, with `program` in its front pane.
    static func verdict(_ readings: [Reading]?, clientPID: Int32, session: String, program: String) -> Verdict {
        guard let readings, isUnambiguousSessionName(session) else { return .unconfirmed }
        let own = readings.filter { $0.clientPID == clientPID }
        guard own.count == 1, let client = own.first, client.session == session,
              !client.readOnly, !client.control else { return .unconfirmed }
        if client.dead || client.program != program { return .notAgent }
        if client.inMode { return .paneBusyWithMode }
        if client.inputOff { return .unconfirmed }
        return .confirmed
    }

    /// Ask the server `tmux` talks to. Off the main thread, bounded in time and size; nil
    /// when there is no server, tmux fails or the answer is cut off.
    static func read(tmux: String, timeout: TimeInterval = 3) async -> [Reading]? {
        await Task.detached(priority: .utility) { () -> [Reading]? in
            let process = Process()
            if tmux.hasPrefix("/") {
                process.executableURL = URL(fileURLWithPath: tmux)
                process.arguments = arguments
            } else {
                process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                process.arguments = [tmux] + arguments
            }
            var environment = ProcessInfo.processInfo.environment
            environment.removeValue(forKey: "TMUX")
            environment.removeValue(forKey: "TMUX_PANE")
            process.environment = environment
            let out = Pipe()
            process.standardOutput = out
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return nil }
            guard let data = BoundedProcessOutput.read(process, from: out, limit: 64 * 1024, timeout: timeout),
                  process.terminationStatus == 0 else { return nil }
            return parse(String(decoding: data, as: UTF8.self))
        }.value
    }
}
