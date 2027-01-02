import Foundation

/// Lane status from `claude agents --json`, which lists Claude Code's
/// background sessions (`claude --bg`) and the interactive ones already
/// running, each with its name, folder and what it is doing.
public enum ClaudeAgentsList {
    /// The `event` of every record read from the list.
    public static let event = "claude agents"
    /// The `message` of a record for a background session (`claude --bg`),
    /// as against an interactive one.
    public static let backgroundMessage = "background session"
    struct Entry: Decodable {
        var id: String?
        var pid: Int?
        var sessionId: String?
        var name: String?
        var cwd: String?
        var kind: String?
        /// Interactive sessions: `idle` or `busy`.
        var status: String?
        /// Background sessions: `working`, `blocked` or `done`.
        var state: String?
    }

    /// Records for the listed sessions; the session's name is its lane.
    /// Interactive sessions are left out unless asked for: those running in
    /// tmux lanes already report through hooks, and a poll would outdate a
    /// permission prompt a hook just recorded.
    public static func parse(_ data: Data, includeInteractive: Bool = false, now: Date = Date(),
                             isResting: (String) -> Bool = { isResting(id: $0) },
                             hasSubagents: (String) -> Bool = { hasSubagents(id: $0) },
                             isIdleAtPrompt: (String) -> Bool = { isIdleAtPrompt(id: $0) }) -> [LaneStatus] {
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return [] }
        return entries.compactMap { entry in
            if !includeInteractive, entry.kind != "background" { return nil }
            let state: LaneState
            switch entry.state ?? entry.status {
            case "working" where entry.kind == "background" && entry.id.map(isResting) == true: state = .done
            // A session whose own turn ended while its subagents still run is
            // working, not idle or done.
            case let value where (value == "done" || value == "idle") && entry.kind == "background"
                && entry.id.map(hasSubagents) == true: state = .running
            case "working", "busy": state = .running
            // The list says "blocked" for a session sitting at an empty prompt
            // too (after /clear, or a fresh start); only a question or a
            // permission prompt needs the person.
            case "blocked" where entry.kind == "background" && entry.id.map(isIdleAtPrompt) == true: state = .done
            case "blocked": state = .waitingForInput
            case "done", "idle": state = .done
            default: return nil
            }
            return LaneStatus(agent: "claude", state: state, lane: entry.name, directory: entry.cwd,
                              sessionID: entry.sessionId ?? entry.id,
                              message: entry.kind.map { "\($0) session" },
                              event: event, updatedAt: now, agentID: entry.id,
                              workerRunning: entry.status != nil || entry.pid != nil)
        }
    }

    struct JobState: Decodable {
        struct InFlight: Decodable { var tasks: Int?; var kinds: [String]? }
        struct Ask: Decodable { var text: String? }
        var state: String?
        var tempo: String?
        var detail: String?
        var needs: String?
        var needsAsk: Ask?
        var inFlight: InFlight?
    }

    /// Whether a background session the list calls blocked is only idle at an
    /// empty prompt. Its job file then still says `working` (a session that
    /// really waits says `blocked`) and carries no question (`needsAsk`,
    /// `needs`), with nothing in flight. A job file that cannot be read
    /// leaves the list's word standing.
    public static func isIdleAtPrompt(id: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let job = jobState(id: id, environment: environment) else { return false }
        let asks = [job.needsAsk?.text, job.needs].contains { !($0 ?? "").isEmpty }
        return job.state != "blocked" && !asks && (job.inFlight?.tasks ?? 0) == 0
    }

    /// Whether a background session the list calls working has in fact come
    /// to rest: its job file (`~/.claude/jobs/<id>/state.json`) says its tempo
    /// is idle with no task running. A session left with a queued input that
    /// never arrives stays "working" in the list while it waits at its prompt.
    public static func isResting(id: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let job = jobState(id: id, environment: environment) else { return false }
        return job.tempo == "idle" && (job.inFlight?.tasks ?? 0) == 0
    }

    /// Whether a background session still has subagents of its own running,
    /// as its job file lists them (`local_agent` among the kinds in flight).
    /// Background shells alone do not count: a long watch would otherwise
    /// keep a finished session looking busy.
    public static func hasSubagents(id: String, environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        guard let job = jobState(id: id, environment: environment), (job.inFlight?.tasks ?? 0) > 0 else { return false }
        return job.inFlight?.kinds?.contains { $0.hasSuffix("agent") } == true
    }

    /// What a background session's job file says it waits for (`question`),
    /// in the session's own words, and the short line Claude keeps about
    /// where it stands (`standing`). Nil for what the file does not say.
    public static func jobText(id: String, environment: [String: String] = ProcessInfo.processInfo.environment)
        -> (question: String?, standing: String?) {
        guard let job = jobState(id: id, environment: environment) else { return (nil, nil) }
        func text(_ value: String?) -> String? {
            guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
            return value
        }
        return (text(job.needsAsk?.text) ?? text(job.needs), text(job.detail))
    }

    static func jobState(id: String, environment: [String: String]) -> JobState? {
        guard id.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" }), !id.isEmpty else { return nil }
        let config = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        let file = config.appendingPathComponent("jobs").appendingPathComponent(id).appendingPathComponent("state.json")
        guard let data = try? Data(contentsOf: file), data.count < 1_000_000 else { return nil }
        return try? JSONDecoder().decode(JobState.self, from: data)
    }

    /// Run `claude agents --json` and parse it. Empty when Claude is missing
    /// or the call fails or takes longer than `timeout`.
    public static func fetch(binary: URL, includeInteractive: Bool = false, timeout: TimeInterval = 10) -> [LaneStatus] {
        guard let data = fetchData(binary: binary, timeout: timeout) else { return [] }
        return parse(data, includeInteractive: includeInteractive)
    }

    /// The raw output of `claude agents --json`, or nil when the call fails.
    public static func fetchData(binary: URL, timeout: TimeInterval = 10) -> Data? {
        let process = Process()
        process.qualityOfService = .utility
        process.executableURL = binary
        process.arguments = ["agents", "--json"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let deadline = DispatchTime.now() + timeout
        DispatchQueue.global(qos: .background).asyncAfter(deadline: deadline) { if process.isRunning { process.terminate() } }
        // Not to end of file alone: a terminal started while this ran can hold the pipe open for hours.
        let data = BoundedProcessOutput.drain(pipe.fileHandleForReading, limit: 32 << 20, process: process,
                                              deadline: Date().addingTimeInterval(timeout + 3)) {
            if process.isRunning { process.terminate() }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        return data
    }

    /// Records from a list shared by every app on the Mac.
    ///
    /// Each `claude agents --json` run starts a few dozen processes, so apps
    /// that each polled it would multiply that cost. The output is kept in
    /// one file, `claude-agents.json` beside the lane status folder. A reader
    /// uses that file while it is younger than `maxAge`; otherwise one app,
    /// holding `claude-agents.lock`, fetches and replaces it while the others
    /// keep reading the old copy. Records are stamped with the file's time,
    /// so a newer hook record still wins.
    public static func shared(cache: URL, maxAge: TimeInterval = 25, includeInteractive: Bool = false,
                              now: Date = Date(), fetch: () -> Data?) -> [LaneStatus] {
        let fm = FileManager.default
        func cached() -> (Data, Date)? {
            guard let date = (try? fm.attributesOfItem(atPath: cache.path))?[.modificationDate] as? Date,
                  let data = try? Data(contentsOf: cache) else { return nil }
            return (data, date)
        }
        func records(_ hit: (Data, Date)) -> [LaneStatus] {
            parse(hit.0, includeInteractive: includeInteractive, now: hit.1)
        }
        if let hit = cached(), now.timeIntervalSince(hit.1) < maxAge { return records(hit) }

        try? fm.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lockPath = cache.deletingPathExtension().appendingPathExtension("lock").path
        let fd = open(lockPath, O_CREAT | O_RDWR, 0o644)
        guard fd >= 0 else { return cached().map(records) ?? [] }
        defer { close(fd) }
        // Another app is fetching right now: read what is there.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return cached().map(records) ?? [] }
        defer { flock(fd, LOCK_UN) }
        // It may have finished between the first look and the lock.
        if let hit = cached(), Date().timeIntervalSince(hit.1) < maxAge { return records(hit) }
        guard let data = fetch() else { return cached().map(records) ?? [] }
        try? data.write(to: cache, options: .atomic)
        return records((data, cached()?.1 ?? Date()))
    }

    /// `shared(...)` running `claude agents --json` from `binary`.
    public static func shared(binary: URL, cache: URL, maxAge: TimeInterval = 25,
                              includeInteractive: Bool = false) -> [LaneStatus] {
        shared(cache: cache, maxAge: maxAge, includeInteractive: includeInteractive) {
            fetchData(binary: binary)
        }
    }
}
