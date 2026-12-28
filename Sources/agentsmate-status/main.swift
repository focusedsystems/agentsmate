import Foundation
import AgentsMateStatus

// agentsmate-status — writes lane status records for apps using AgentsMate.
//
//   agentsmate-status claude
//       A Claude Code hook. Reads the hook's JSON on stdin. When the person
//       sent a message to many sessions (Message All), prints it for this one.
//   agentsmate-status codex [--then <program> [args…]] <payload-json>
//       A Codex `notify` program. Codex appends the JSON payload as the last
//       argument; `--then` runs another notify program with the same payload,
//       because Codex takes only one.
//   agentsmate-status codex-hook
//       A Codex hook for `PostToolUse` and `UserPromptSubmit`, which only
//       prints such a message. It writes no status.
//   agentsmate-status list
//       Print every record as JSON.
//   agentsmate-status note [--lane <lane>] [--text <text>] [--progress <0-1>]
//                          [--log <line>] [--clear]
//       From a script in a lane: set the line of status text and progress its
//       row shows, or add a log line. The lane is found as the hooks find it,
//       or named with --lane. --progress -1 removes the bar.
//
//   agentsmate-status displayed [--app <bundle id>] [--file <path>] [--json]
//                               [--compare <live-sessions.json>] [--scope <folder>]…
//       Print what an app's sidebar and All Agents board show (its
//       displayed.json). With --compare, list the snapshot's sessions no row
//       shows and the rows that claim a running session the snapshot lacks.
//
// A hook must never block or fail its agent, so every error is swallowed
// and the exit status is always 0.

let args = Array(CommandLine.arguments.dropFirst())
let directory = LaneStatusDirectory.default()

/// The lane this agent runs in: its tmux session's name; outside tmux, the
/// lane a background-session launcher put in `CLAUDE_LANE`, or the lane id an
/// app put in `AGENTSMATE_LANE` for an agent it started directly. A tmux session takes its environment from the tmux
/// server, so inside one that variable belongs to some other lane.
func tmuxLane() -> String? {
    let env = ProcessInfo.processInfo.environment
    if let key = env["CODEX_LANE_KEY"], !key.isEmpty { return key }
    guard let tmux = env["TMUX"], !tmux.isEmpty else {
        // A lane that runs as a background session rather than in tmux names
        // itself in CLAUDE_LANE.
        for key in ["CLAUDE_LANE", "AGENTSMATE_LANE"] {
            if let value = env[key], !value.isEmpty { return value }
        }
        return nil
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    var arguments = ["tmux", "display-message", "-p"]
    if let pane = env["TMUX_PANE"], !pane.isEmpty { arguments += ["-t", pane] }
    arguments.append("#S")
    process.arguments = arguments
    let pipe = Pipe()
    process.standardOutput = pipe
    process.standardError = FileHandle.nullDevice
    guard (try? process.run()) != nil else { return nil }
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let name = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
}

switch args.first {
case "claude":
    let input = FileHandle.standardInput.readDataToEndOfFile()
    if let status = StatusEvents.claude(hookInput: input, lane: tmuxLane()) {
        try? directory.write(status)
    }
    let notices = NoticeDirectory.default()
    notices.claudeTurnEnded(hookInput: input)
    if let output = notices.deliver(hookInput: input, agent: "claude") { FileHandle.standardOutput.write(output) }

case "codex-hook":
    let input = FileHandle.standardInput.readDataToEndOfFile()
    if let output = NoticeDirectory.default().deliver(hookInput: input, agent: "codex") {
        FileHandle.standardOutput.write(output)
    }

case "codex":
    var rest = Array(args.dropFirst())
    guard let payload = rest.popLast() else { break }
    // A Codex run that another Codex started as a tool inherits the lane's environment, and would report its
    // own thread under the lane's name in place of the lane's own conversation. It writes nothing.
    // Codex's shared daemon holds many lanes' chats with one lane's environment: its records name no lane, and an
    // app finds each by the chat its row shows.
    let daemon = NestedCodexRun.isFromAppServer(notifier: getppid(), lookup: NestedCodexRun.systemProcess,
                                                arguments: NestedCodexRun.systemArguments)
    if daemon || !NestedCodexRun.isNested(notifier: getppid(), lookup: NestedCodexRun.systemProcess),
       let status = StatusEvents.codex(notifyPayload: Data(payload.utf8), lane: daemon ? nil : tmuxLane()) {
        try? directory.write(status)
    }
    NoticeDirectory.default().codexTurnEnded(notifyPayload: Data(payload.utf8))
    if rest.first == "--then", rest.count > 1 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = Array(rest.dropFirst()) + [payload]
        try? process.run()
    }

case "note":
    var rest = Array(args.dropFirst())
    var lane: String?, text: String?, progress: Double?, line: String?, clear = false
    while !rest.isEmpty {
        let flag = rest.removeFirst()
        func value() -> String? { rest.isEmpty ? nil : rest.removeFirst() }
        switch flag {
        case "--lane": lane = value()
        case "--text": text = value()
        case "--progress": progress = value().flatMap(Double.init)
        case "--log": line = value()
        case "--clear": clear = true
        default: break
        }
    }
    if let lane = lane ?? tmuxLane() {
        try? directory.updateNote(lane: lane, text: text, progress: progress, log: line, clear: clear)
    } else {
        FileHandle.standardError.write(Data("agentsmate-status: not in a lane; pass --lane\n".utf8))
    }

case "list":
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    if let data = try? encoder.encode(directory.readAll()) {
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data("\n".utf8))
    }

case "displayed":
    // Unlike the hooks, this is a command a person or a tool runs, so its
    // exit status says what it found: 0 clean, 1 differences, 2 unreadable.
    exit(DisplayedCommand.run(Array(args.dropFirst()),
                              out: { FileHandle.standardOutput.write(Data($0.utf8)) },
                              err: { FileHandle.standardError.write(Data($0.utf8)) }))

default:
    FileHandle.standardError.write(Data("usage: agentsmate-status claude | codex [--then <program> …] <json> | codex-hook | list | displayed [--app <bundle id>] [--json] [--compare <live-sessions.json>]\n".utf8))
}
exit(0)
